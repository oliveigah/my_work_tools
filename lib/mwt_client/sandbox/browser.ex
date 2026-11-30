defmodule MWTClient.Sandbox.Browser do
  @moduledoc """
  Opening a URL from the VM in your browser, here, once you approve it.

  Programs open a browser through a few standard hooks: the `BROWSER`
  variable (Python's `webbrowser`, `gh`) and the `xdg-open` command (Node,
  Go and most others). In the VM both lead to `mwt open`, so a login that
  opens a browser asks you whether an agent started it or a program did on
  its own: Antigravity's "Log in with Google" runs when you click it in
  Zed, with no agent at work.

  A URL from the VM is the VM's word. `parse/1` takes only `http` and
  `https`, in plain characters, without a user name or a percent-encoded
  site, reads its site as a browser does (WHATWG's URL standard), and works
  out the site it goes to and, for a login that sends your browser back to
  a port on loopback (`redirect_uri=http://127.0.0.1:PORT/`, the native-app
  redirect of RFC 8252), that port: its `callback`. That port is the VM's,
  not this machine's: `MWTClient.Sandbox.Browser.Callback` takes the one
  request your browser makes to it here and passes it on. What the card
  shows and what opens is the URL as MWT read it.

  What it passed into the VM, the activity log shows: the request's
  path and query, as the program there got them (`opened/3`), the one
  thing of your browser the VM receives.

  `open/2` hands the URL to `xdg-open`, in a session of its own, or to what
  a test puts in its place (`config :mwt_client, MWTClient.Sandbox.Browser,
  open: fun`, called with the identity and the URL).
  """

  alias MWTClient.Sandbox.Browser.Callback
  alias MWTClient.Sandbox.EventDetails

  @max_bytes 8_192

  @type callback :: %{host: String.t(), port: 1..65_535}
  @type t :: %{url: String.t(), site: String.t(), callback: callback() | nil}

  # A loopback redirect with its port written out: the host as the VM's
  # program listens on it, which is where it gets the request back.
  @loopback ~r"\Ahttp://(127\.0\.0\.1|localhost|\[::1\]):(\d{1,5})(?:[/?#]|\z)"i

  @doc """
  The URL, where it goes, and the loopback port a login there sends your
  browser back to, if any.

      iex> MWTClient.Sandbox.Browser.parse("https://Accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A56123%2F&x=1")
      {:ok, %{url: "https://Accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A56123%2F&x=1", site: "accounts.google.com", callback: %{host: "127.0.0.1", port: 56123}}}

      iex> MWTClient.Sandbox.Browser.parse("https://example.com/docs")
      {:ok, %{url: "https://example.com/docs", site: "example.com", callback: nil}}

      iex> MWTClient.Sandbox.Browser.parse("file:///etc/passwd")
      {:error, "MWT opens only http and https URLs in your browser."}
  """
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(url) when is_binary(url) do
    with :ok <- plain(url),
         {:ok, read, uri} <- read(url),
         :ok <- web(uri),
         {:ok, callback} <- callback(uri.query) do
      {:ok, %{url: read, site: String.downcase(uri.host), callback: callback}}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _part} -> {:error, "That isn't a URL MWT can read."}
    end
  end

  def parse(_url), do: {:error, "That isn't a URL MWT can read."}

  # Strictly, as RFC 3986 has it, up to the path: the part that says where
  # the browser goes. After it, browsers take characters the RFC doesn't
  # (`[` in a query, say), so they are read percent-encoded; the URL opened,
  # as the card shows it, is the one read, never the one given.
  defp read(url) do
    case URI.new(url) do
      {:ok, uri} ->
        {:ok, url, uri}

      {:error, _part} ->
        with [_, head, rest] <-
               Regex.run(~r"\A([A-Za-z][A-Za-z0-9+.-]*://[^/?#]*)([/?#].*)\z"s, url),
             read =
               head <> String.replace(rest, ~r"[^A-Za-z0-9\-._~:/?#@!$&'()*+,;=%]", &percent/1),
             {:ok, uri} <- URI.new(read) do
          {:ok, read, uri}
        else
          _unreadable -> {:error, :unreadable}
        end
    end
  end

  defp percent(char), do: "%" <> Base.encode16(char)

  defp plain(url) do
    cond do
      byte_size(url) > @max_bytes ->
        {:error, "MWT opens URLs of at most #{@max_bytes} bytes."}

      # Printable ASCII only: nothing on the card hides or reorders text,
      # and a URL's own characters are percent-encoded.
      not String.match?(url, ~r/\A[\x21-\x7e]+\z/) ->
        {:error, "MWT opens only URLs written in plain characters, with no spaces."}

      true ->
        :ok
    end
  end

  defp web(%URI{scheme: scheme, host: host, userinfo: userinfo}) do
    cond do
      not is_binary(scheme) or String.downcase(scheme) not in ["http", "https"] ->
        {:error, "MWT opens only http and https URLs in your browser."}

      host in [nil, ""] ->
        {:error, "That URL names no site."}

      userinfo != nil ->
        {:error,
         "MWT doesn't open URLs with a user name in them: what comes before @ hides the site."}

      # A browser decodes it (`%31%32%37.0.0.1` is 127.0.0.1), so the
      # card would show a site the page doesn't go to.
      String.contains?(host, "%") ->
        {:error,
         "MWT doesn't open URLs with % in their site: a browser decodes it, so the site shown " <>
           "wouldn't be the one it goes to."}

      true ->
        case site(host) do
          :error -> {:error, "That isn't a URL MWT can read."}
          site -> if loopback?(site), do: {:error, on_loopback()}, else: :ok
        end
    end
  end

  defp on_loopback,
    do:
      "That URL is on loopback: on the user's machine it would reach their own programs, not " <>
        "the VM's. A server in the VM opens at the VM's address there, on a port from " <>
        "#{MWTClient.Sandbox.Ports.range_text()}: see mwt ports."

  # The site as a browser reads a host (WHATWG's URL standard): an IPv6
  # address, in brackets; an IPv4 address when its last label is a number,
  # in decimal or in hex after 0x, whatever the others are; else a name.
  # One that ends in a number and isn't an address, a browser refuses:
  # `:error`.
  defp site(host) do
    name = host |> String.downcase() |> String.trim_trailing(".")
    last = name |> String.split(".") |> List.last()

    cond do
      String.contains?(name, ":") ->
        case :inet.parse_ipv6strict_address(String.to_charlist(name)) do
          {:ok, address} -> {:ipv6, address}
          {:error, _not} -> :error
        end

      Regex.match?(~r/\A([0-9]+|0x[0-9a-f]*)\z/, last) ->
        ipv4(String.split(name, "."))

      true ->
        {:name, name}
    end
  end

  # Up to four numbers, each decimal, octal after a 0 or hex after 0x
  # (`0x` alone is 0), all but the last a byte and the last filling the
  # bytes left: `127.1`, `0x7f.0.0.1`, `2130706433`, `0x0`, `0x00.0`.
  defp ipv4(labels) do
    numbers = Enum.map(labels, &ipv4_number/1)
    {first, [last]} = Enum.split(numbers, -1)

    if length(numbers) <= 4 and :error not in numbers and Enum.all?(first, &(&1 <= 255)) and
         last < 256 ** (5 - length(numbers)) do
      {:ipv4,
       first
       |> Enum.with_index()
       |> Enum.reduce(last, fn {number, at}, address -> address + number * 256 ** (3 - at) end)}
    else
      :error
    end
  end

  defp ipv4_number("0x" <> hex), do: digits(hex, ~r/\A[0-9a-f]*\z/, 16)
  defp ipv4_number("0" <> octal) when octal != "", do: digits(octal, ~r/\A[0-7]+\z/, 8)
  defp ipv4_number(decimal), do: digits(decimal, ~r/\A[0-9]+\z/, 10)

  defp digits("", _digits, 16), do: 0

  defp digits(text, digits, base),
    do: if(Regex.match?(digits, text), do: String.to_integer(text, base), else: :error)

  # What a browser takes for this machine itself: `localhost` and its
  # subdomains, and the loopback and unspecified addresses, `0.0.0.0/8`
  # with them, in any of the forms it reads (`127.1`, `0x7f.0.0.1`, `0x0`,
  # `[::ffff:127.0.0.1]`).
  defp loopback?({:name, name}), do: name == "localhost" or String.ends_with?(name, ".localhost")
  defp loopback?({:ipv4, address}), do: Bitwise.bsr(address, 24) in [0, 127]
  defp loopback?({:ipv6, {0, 0, 0, 0, 0, 0, 0, one}}) when one in [0, 1], do: true

  defp loopback?({:ipv6, {0, 0, 0, 0, 0, 0xFFFF, high, _}}),
    do: Bitwise.bsr(high, 8) in [0, 127]

  defp loopback?({:ipv6, _address}), do: false

  # The login's way back, from its one `redirect_uri`. With more than one,
  # a provider may take another than MWT listens for.
  defp callback(nil), do: {:ok, nil}

  defp callback(query) do
    case for({"redirect_uri", redirect} <- URI.query_decoder(query), do: redirect) do
      [] ->
        {:ok, nil}

      [redirect] ->
        {:ok, way_back(redirect)}

      _more ->
        {:error,
         "That URL has more than one redirect_uri, so MWT can't tell where its sign-in comes " <>
           "back to: open it with one."}
    end
  end

  defp way_back(redirect) do
    with [_, host, port] <- Regex.run(@loopback, redirect),
         port = String.to_integer(port),
         true <- port in 1..65_535 do
      %{host: host |> String.downcase() |> String.trim("[") |> String.trim("]"), port: port}
    else
      _ -> nil
    end
  end

  # Run in the VM with the address the browser was sent to: a GET to the
  # program there, on its loopback, past no proxy and following no
  # redirect; it prints the status the program answered.
  @deliver ~S"""
  import sys, urllib.error, urllib.request

  class Stay(urllib.request.HTTPRedirectHandler):
      def redirect_request(self, *args, **kwargs):
          return None

  opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), Stay)
  try:
      with opener.open(sys.argv[1], timeout=20) as response:
          print(response.status)
  except urllib.error.HTTPError as error:
      print(error.code)
  """

  @doc """
  What `mwt open` does once you allowed it
  (`MWTClient.Sandbox.MwtTools.ask/2`, ask `id`): opens the page, and for a
  login with a way back, listens for it first and waits until it came, as
  long as `MWTClient.Sandbox.Browser.Callback` listens, until the vault
  locks, which ends the listening too, or until the listener ends without
  saying. Once a request came, what it says comes with the details the
  activity log shows: the request MWT passed into the VM.
  """
  @spec opened(String.t(), t(), String.t()) ::
          {:done, String.t()}
          | {:failed, String.t()}
          | {:done | :failed, String.t(), EventDetails.t()}
  def opened(username, %{callback: nil} = page, _id) do
    case open(username, page.url) do
      :ok -> {:done, "It opened in the user's browser."}
      {:error, message} -> {:failed, message}
    end
  end

  def opened(username, %{callback: %{host: host, port: port}} = page, id) do
    deliver = &deliver(username, host, port, &1)
    server = MWTClient.Vault.Store.whereis(MWTClient.Sandbox.Server, username)
    locked = server && Process.monitor(server)

    with {:ok, listener} <-
           Callback.start(port: port, host: host, deliver: deliver, owner: self(), id: id),
         listening = Process.monitor(listener),
         :ok <- open(username, page.url) do
      MWTClient.Sandbox.Server.cast(
        username,
        {:tool_applied, id,
         {:ok,
          "It opened in the user's browser. MWT waits up to 10 minutes for the sign-in to come " <>
            "back to port #{port} here, and passes it on."}}
      )

      receive do
        {:browser_callback, ^id, {:came, target, {:delivered, status} = passed}} ->
          {:done,
           "It opened in the user's browser, and the sign-in came back to port #{port} here, " <>
             "which answered #{status}.", came_back(host, port, target, passed)}

        {:browser_callback, ^id, {:came, target, {:error, message} = passed}} ->
          {:failed,
           "It opened in the user's browser, but the sign-in didn't reach port #{port} here: #{message}",
           came_back(host, port, target, passed)}

        {:browser_callback, ^id, :timeout} ->
          {:failed, "It opened in the user's browser, and no sign-in came back in 10 minutes."}

        {:DOWN, ^locked, :process, _server, _reason} ->
          {:failed, "MWT locked before the sign-in came back."}

        # A listener says how it ended before it ends: one that ends
        # without saying crashed.
        {:DOWN, ^listening, :process, _listener, _reason} ->
          {:failed,
           "It opened in the user's browser, but MWT stopped listening on port #{port} for the " <>
             "sign-in coming back: sign in again."}
      end
    else
      {:error, message} -> {:failed, message}
    end
  end

  # What the activity log shows of a login's way back: the request MWT
  # passed into the VM, whole, as the program there got it (the code a
  # login comes back with is in it), and what that program answered.
  defp came_back(host, port, target, passed) do
    how =
      case passed do
        {:delivered, status} ->
          {"Answered", "#{status}, by the program on port #{port} in the VM"}

        {:error, message} ->
          {"Not passed on", message}
      end

    [
      EventDetails.section("What came back", [
        {"Request", {:code, "GET " <> Callback.vm_url(host, port, target)}},
        how
      ])
    ]
  end

  # The request the browser made, as the program in the VM gets it.
  defp deliver(username, host, port, target) do
    url = Callback.vm_url(host, port, target)

    with %{vm: vm} <- MWTClient.Sandbox.Server.call(username, :projects),
         {:ok, guest} <- MWTClient.Sandbox.Projects.guest(username, vm),
         {:ok, output, 0} <- guest.run.(["python3", "-I", "-c", @deliver, url], 30, 4_096),
         {status, _rest} when status in 100..599 <- Integer.parse(String.trim(output)) do
      {:ok, status}
    else
      {:error, :vm_not_running} -> {:error, "The VM isn't running any more."}
      {:ok, _output, _status} -> {:error, "Nothing listens on port #{port} in the VM any more."}
      _other -> {:error, "MWT couldn't pass it to port #{port} in the VM."}
    end
  catch
    :exit, _locked -> {:error, "MWT locked before it could pass it on."}
  end

  @doc "Opens `url` in your browser, here, for `username`."
  @spec open(String.t(), String.t()) :: :ok | {:error, String.t()}
  def open(username, url) do
    case Application.get_env(:mwt_client, __MODULE__, [])[:open] do
      nil ->
        case MWTClient.Executable.find("xdg-open") do
          nil ->
            {:error,
             "xdg-open isn't installed here, so MWT can't open the URL: open it yourself."}

          opener ->
            {program, args} = command_line(opener, url, MWTClient.Executable.find("setsid"))
            # xdg-open hands the URL to the browser and returns; one that
            # starts the browser may stay with it, so it isn't waited on.
            MWTClient.LogFile.run_detached("xdg-open, opening a URL from the VM", program, args,
              said?: false
            )
        end

      fun ->
        fun.(username, url)
    end
  end

  # As `MWTClient.Sandbox.Zed` starts Zed: in a session of its own, so the
  # browser outlives MWT, with its output away from MWT's pipe.
  defp command_line(opener, url, nil), do: {opener, [url]}

  defp command_line(opener, url, setsid),
    do: {"/bin/sh", ["-c", ~s(exec "$0" -f "$@" </dev/null >/dev/null 2>&1), setsid, opener, url]}
end
