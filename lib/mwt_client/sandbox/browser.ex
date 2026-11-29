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
  `https`, in plain characters and without a user name, and works out the
  site it goes to and, for a login that sends your browser back to a port
  on loopback (`redirect_uri=http://127.0.0.1:PORT/`, the native-app
  redirect of RFC 8252), that port: its `callback`. That port is the VM's,
  not this machine's: `MWTClient.Sandbox.Browser.Callback` takes the one
  request your browser makes to it here and passes it on.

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
         {:ok, uri} <- read(url),
         :ok <- web(uri) do
      {:ok, %{url: url, site: String.downcase(uri.host), callback: callback(uri.query)}}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _part} -> {:error, "That isn't a URL MWT can read."}
    end
  end

  def parse(_url), do: {:error, "That isn't a URL MWT can read."}

  # Strictly, as RFC 3986 has it, up to the path: the part that says where
  # the browser goes. After it, browsers take characters the RFC doesn't
  # (`[` in a query, say), so they are read percent-encoded; the URL opened
  # is the one given.
  defp read(url) do
    with {:error, _part} <- URI.new(url),
         [_, head, rest] <- Regex.run(~r"\A([A-Za-z][A-Za-z0-9+.-]*://[^/?#]*)([/?#].*)\z"s, url),
         {:ok, uri} <-
           URI.new(
             head <> String.replace(rest, ~r"[^A-Za-z0-9\-._~:/?#@!$&'()*+,;=%]", &percent/1)
           ) do
      {:ok, uri}
    else
      {:ok, uri} -> {:ok, uri}
      _unreadable -> {:error, :unreadable}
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

      loopback?(host) ->
        {:error,
         "That URL is on loopback: on the user's machine it would reach their own programs, not " <>
           "the VM's. A server in the VM opens at the VM's address there, on a port from " <>
           "#{MWTClient.Sandbox.Ports.range_text()}: see mwt ports."}

      true ->
        :ok
    end
  end

  # What a browser takes for this machine itself: `localhost` and its
  # subdomains, and the loopback and unspecified addresses in any of the
  # forms it reads (`127.1`, `0x7f.0.0.1`, `[::ffff:127.0.0.1]`).
  defp loopback?(host) do
    name = host |> String.downcase() |> String.trim_trailing(".")

    name == "localhost" or String.ends_with?(name, ".localhost") or
      case :inet.parse_address(String.to_charlist(name)) do
        {:ok, {127, _, _, _}} -> true
        {:ok, {0, 0, 0, 0}} -> true
        {:ok, {0, 0, 0, 0, 0, 0, 0, one}} when one in [0, 1] -> true
        {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, _}} -> Bitwise.bsr(high, 8) in [0, 127]
        _ -> false
      end
  end

  defp callback(nil), do: nil

  defp callback(query) do
    redirect =
      try do
        URI.decode_query(query)["redirect_uri"]
      rescue
        ArgumentError -> nil
      end

    with redirect when is_binary(redirect) <- redirect,
         [_, host, port] <- Regex.run(@loopback, redirect),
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
  long as `MWTClient.Sandbox.Browser.Callback` listens, or until the vault
  locks, which ends the listening too. Once a request came, what it says
  comes with the details the activity log shows: the request MWT passed
  into the VM.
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

    with {:ok, _listening} <-
           Callback.start(port: port, host: host, deliver: deliver, owner: self(), id: id),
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
