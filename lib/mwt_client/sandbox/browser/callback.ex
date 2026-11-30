defmodule MWTClient.Sandbox.Browser.Callback do
  @moduledoc """
  The way back for a login opened in your browser from the VM
  (`MWTClient.Sandbox.Browser`): from when you approve the URL, MWT listens
  here on the loopback port its redirect names, takes the one request your
  browser makes to it, and passes only that request's path and query to
  the same port in the VM, where the program that asked listens.

  Not a forward of the port, as the VM's servers get on its own address
  (`MWTClient.Sandbox.Ports`): your browser sends a request to
  `127.0.0.1:PORT` every cookie it holds for `127.0.0.1` or `localhost`,
  whatever their port, MWT's own among them, and a page the VM answered
  with would run as a site of loopback, beside MWT's. So nothing of the
  request but its target reaches the VM, and nothing of the VM's answer
  reaches your browser: it gets MWT's own page, which says how it went.

  It listens on `127.0.0.1` and, when the redirect names `localhost` or
  `[::1]`, on `::1` too where this machine has it, until a request came,
  for at most `:timeout` (10 minutes), and stops with its owner, the
  identity's sandbox server. A port something here listens on already,
  on either loopback the browser may go to, can't be used: `start/1` says
  so before the URL is opened, since the login would reach that program
  instead. A connection that sends no request (a browser's preconnect) is
  waited on for 10 seconds and doesn't count, nor does a request other
  than a GET, which a redirect never is.
  """

  @timeout :timer.minutes(10)
  @request_timeout 10_000
  @max_target 8_192

  @typedoc """
  How it ended: a request came, with its target (path and query), and
  what came of passing it on; or none came in time.
  """
  @type result ::
          {:came, String.t(), {:delivered, pos_integer()} | {:error, String.t()}} | :timeout

  @doc """
  Starts listening. Options: `:port`, `:host` (as the redirect names it:
  `127.0.0.1`, `localhost` or `::1`), `:deliver` (called with the
  request's target, returns `{:ok, status}` or `{:error, message}`),
  `:owner` (told `{:browser_callback, id, result}` when it ends, with the
  target it passed on, for the activity log) and `:id`, and for tests
  `:timeout`.
  """
  @spec start(keyword()) :: {:ok, pid()} | {:error, String.t()}
  def start(opts) do
    caller = self()
    ref = make_ref()

    {:ok, pid} =
      Task.Supervisor.start_child(MWTClient.Sandbox.TaskSupervisor, fn ->
        run(opts, caller, ref)
      end)

    monitor = Process.monitor(pid)

    receive do
      {^ref, :listening} ->
        Process.demonitor(monitor, [:flush])
        {:ok, pid}

      {^ref, {:error, message}} ->
        Process.demonitor(monitor, [:flush])
        {:error, message}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, "MWT couldn't listen for the sign-in coming back (#{inspect(reason)})."}
    end
  end

  @doc "The address the program in the VM gets the request at."
  @spec vm_url(String.t(), 1..65_535, String.t()) :: String.t()
  def vm_url("::1", port, target), do: "http://[::1]:#{port}#{target}"
  def vm_url(host, port, target), do: "http://#{host}:#{port}#{target}"

  defp run(opts, caller, ref) do
    port = Keyword.fetch!(opts, :port)
    owner = Keyword.fetch!(opts, :owner)

    case listen(port, Keyword.fetch!(opts, :host)) do
      {:ok, sockets} ->
        Process.monitor(owner)
        me = self()
        for socket <- sockets, do: spawn_link(fn -> accept(socket, me) end)
        send(caller, {ref, :listening})
        deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @timeout)
        result = wait(opts, owner, deadline)
        Enum.each(sockets, &:gen_tcp.close/1)
        if result != :owner_down, do: send(owner, {:browser_callback, opts[:id], result})

      {:error, message} ->
        send(caller, {ref, {:error, message}})
    end
  end

  defp listen(port, host) do
    options = [
      :binary,
      active: false,
      packet: :http_bin,
      packet_size: @max_target,
      reuseaddr: true
    ]

    with {:ok, socket} <- :gen_tcp.listen(port, [ip: {127, 0, 0, 1}] ++ options),
         {:ok, ipv6} <- other_loopback(port, host, options, socket) do
      {:ok, [socket | ipv6]}
    else
      {:error, :eaddrinuse} ->
        {:error,
         "Something on your machine already listens on port #{port}, where this sign-in comes back: " <>
           "stop it, or sign in again in the VM, which picks another port."}

      {:error, :eacces} ->
        {:error, "Port #{port}, where this sign-in comes back, needs root on your machine."}

      {:error, reason} ->
        {:error, "MWT couldn't listen on port #{port} for the sign-in coming back (#{reason})."}
    end
  end

  # The other loopback only for a name that may lead there, and only where
  # this machine has it. A browser sent to `localhost` may try `[::1]`
  # first: a port in use there is in use, as on 127.0.0.1.
  defp other_loopback(port, host, options, ipv4) when host in ["localhost", "::1"] do
    case :gen_tcp.listen(port, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}] ++ options) do
      {:ok, socket} ->
        {:ok, [socket]}

      {:error, reason} when reason in [:eafnosupport, :eaddrnotavail] ->
        {:ok, []}

      {:error, reason} ->
        :gen_tcp.close(ipv4)
        {:error, reason}
    end
  end

  defp other_loopback(_port, _host, _options, _ipv4), do: {:ok, []}

  defp accept(socket, server) do
    case :gen_tcp.accept(socket) do
      {:ok, conn} ->
        pid = spawn(fn -> request(conn, server) end)
        :ok = :gen_tcp.controlling_process(conn, pid)
        send(pid, :go)
        accept(socket, server)

      {:error, _closed} ->
        :ok
    end
  end

  # One connection: its request line only. Headers, cookies among them,
  # are never read.
  defp request(conn, server) do
    receive do
      :go -> :ok
    end

    page =
      case :gen_tcp.recv(conn, 0, @request_timeout) do
        {:ok, {:http_request, method, {:abs_path, target}, _version}} ->
          ask(server, method, target)

        _other ->
          nil
      end

    if page, do: :gen_tcp.send(conn, page)
    :gen_tcp.close(conn)
  end

  defp ask(server, method, target) do
    ref = Process.monitor(server)
    send(server, {:request, self(), method, target})

    receive do
      {:page, page} ->
        Process.demonitor(ref, [:flush])
        page

      {:DOWN, ^ref, :process, _pid, _reason} ->
        response(
          410,
          "This sign-in is over",
          "MWT stopped waiting for it. Sign in again from the VM."
        )
    end
  end

  defp wait(opts, owner, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:request, from, :GET, target} ->
        if valid_target?(target) do
          passed = deliver(opts[:deliver], target)
          send(from, {:page, page(passed)})
          {:came, target, passed}
        else
          send(
            from,
            {:page, response(400, "Not a sign-in", "MWT passes on only a plain path and query.")}
          )

          wait(opts, owner, deadline)
        end

      {:request, from, _method, _target} ->
        send(from, {:page, response(405, "Not a sign-in", "A sign-in comes back with a GET.")})
        wait(opts, owner, deadline)

      {:DOWN, _ref, :process, ^owner, _reason} ->
        :owner_down
    after
      left -> :timeout
    end
  end

  defp valid_target?(target),
    do:
      byte_size(target) <= @max_target and String.starts_with?(target, "/") and
        String.match?(target, ~r/\A[\x21-\x7e]+\z/)

  defp deliver(fun, target) do
    case fun.(target) do
      {:ok, status} -> {:delivered, status}
      {:error, message} -> {:error, message}
    end
  end

  defp page({:delivered, status}) when status in 200..399,
    do:
      response(
        200,
        "Back to the VM",
        "MWT passed this sign-in back to the program in the VM that asked for it. You can close this tab."
      )

  defp page({:delivered, status}),
    do:
      response(
        200,
        "The VM's program said no",
        "MWT passed this sign-in back to the VM, and the program there answered #{status}. " <>
          "Look there for why, and sign in again."
      )

  defp page({:error, message}),
    do: response(502, "This sign-in didn't reach the VM", message)

  # MWT's own page: no script, nothing loaded, no cookie set.
  defp response(status, title, text) do
    body = """
    <!DOCTYPE html>
    <html lang="en">
    <head><meta charset="utf-8"><title>#{escape(title)} · MWT</title></head>
    <body style="font-family: system-ui, sans-serif; max-width: 36rem; margin: 15vh auto; padding: 0 1.5rem; color: #1f2937;">
    <h1 style="font-size: 1.25rem;">#{escape(title)}</h1>
    <p style="line-height: 1.5;">#{escape(text)}</p>
    </body>
    </html>
    """

    [
      "HTTP/1.1 #{status} #{reason(status)}\r\n",
      "Content-Type: text/html; charset=utf-8\r\n",
      "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\n",
      "Cache-Control: no-store\r\n",
      "Referrer-Policy: no-referrer\r\n",
      "Connection: close\r\n",
      "Content-Length: #{byte_size(body)}\r\n\r\n",
      body
    ]
  end

  defp reason(200), do: "OK"
  defp reason(400), do: "Bad Request"
  defp reason(405), do: "Method Not Allowed"
  defp reason(410), do: "Gone"
  defp reason(502), do: "Bad Gateway"

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
