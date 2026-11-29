defmodule MWTClient.Sandbox.BrowserTest do
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox.Browser
  alias MWTClient.Sandbox.Browser.Callback

  doctest Browser

  describe "a URL from the VM" do
    test "is http or https, in plain characters, and names its site" do
      assert {:ok, %{site: "example.com", callback: nil}} =
               Browser.parse("HTTPS://Example.COM/a?b=c")

      for url <- ["ftp://example.com/", "javascript:alert(1)", "example.com", "https:///path"],
          do: assert({:error, _} = Browser.parse(url), url)

      assert {:error, "MWT opens only URLs written in plain characters" <> _} =
               Browser.parse("https://example.com/a b")

      # Text that would read in another order, or not at all, on the card.
      assert {:error, _} =
               Browser.parse("https://example.com/" <> <<0xE2, 0x80, 0xAE>> <> "gnp.exe")

      assert {:error, _} = Browser.parse("https://example.com/\n")
      assert {:error, _} = Browser.parse(String.duplicate("a", 9_000))
      assert {:error, _} = Browser.parse(nil)
    end

    test "with a user name is refused: it hides the site" do
      assert {:error, "MWT doesn't open URLs with a user name" <> _} =
               Browser.parse("https://accounts.google.com@evil.example/")

      # A browser ends the site at a backslash, as at a slash: MWT reads
      # none there, so the two can't disagree on where it goes.
      for url <- ["https://good.example\\@evil.example/", "https://good.example\\.evil.example/"],
          do: assert({:error, "That isn't a URL MWT can read."} = Browser.parse(url), url)

      # After the site, what browsers take and the RFC doesn't is read.
      assert {:ok, %{site: "a.example", callback: %{host: "::1", port: 9}}} =
               Browser.parse(~s(https://a.example/p?q={"x":[1]}&redirect_uri=http://[::1]:9/))
    end

    test "on loopback is refused, in every form a browser reads it" do
      for host <-
            ~w(localhost LOCALHOST. app.localhost 127.0.0.1 127.1 0x7f.0.0.1 2130706433 0.0.0.0 [::1] [::] [::ffff:127.0.0.1]) do
        assert {:error, "That URL is on loopback" <> _} = Browser.parse("http://#{host}:4111/"),
               host
      end

      assert {:ok, _} = Browser.parse("https://localhost.example.com/")
    end

    test "a loopback redirect with its port is the login's way back" do
      redirect = URI.encode_www_form("http://127.0.0.1:56123/")

      assert {:ok, %{callback: %{host: "127.0.0.1", port: 56_123}}} =
               Browser.parse("https://accounts.google.com/auth?redirect_uri=#{redirect}&scope=x")

      assert {:ok, %{callback: %{host: "localhost", port: 8085}}} =
               Browser.parse("https://login.example/?redirect_uri=http://localhost:8085/callback")

      assert {:ok, %{callback: %{host: "::1", port: 9000}}} =
               Browser.parse("https://login.example/?redirect_uri=http://[::1]:9000")

      # No port written out, another site, https, or no number: no way back to make.
      for redirect <- [
            "http://127.0.0.1/",
            "http://evil.example:9000/",
            "https://127.0.0.1:9000/",
            "http://127.0.0.1:99999/",
            "%zz"
          ] do
        assert {:ok, %{callback: nil}} =
                 Browser.parse("https://login.example/?redirect_uri=#{redirect}"),
               redirect
      end
    end
  end

  describe "the way back" do
    setup do
      test = self()

      deliver = fn target ->
        send(test, {:delivered, target})
        {:ok, 200}
      end

      %{port: free_port(), deliver: deliver}
    end

    test "passes only the request's target to the VM, and answers with MWT's page", %{
      port: port,
      deliver: deliver
    } do
      assert {:ok, _pid} = start(port, deliver)

      response =
        Req.get!("http://127.0.0.1:#{port}/?state=s1&code=4%2F0Ab",
          headers: [{"cookie", "_mwt_client_key=secret"}],
          retry: false
        )

      assert_receive {:delivered, "/?state=s1&code=4%2F0Ab"}
      assert response.status == 200
      assert response.body =~ "Back to the VM"

      assert Req.Response.get_header(response, "content-security-policy") == [
               "default-src 'none'; style-src 'unsafe-inline'"
             ]

      assert Req.Response.get_header(response, "set-cookie") == []

      assert_receive {:browser_callback, :ask,
                      {:came, "/?state=s1&code=4%2F0Ab", {:delivered, 200}}}

      assert_closed(port)
    end

    test "a port something here listens on already is said, before anything opens", %{
      port: port,
      deliver: deliver
    } do
      {:ok, taken} = :gen_tcp.listen(port, ip: {127, 0, 0, 1})
      on_exit(fn -> :gen_tcp.close(taken) end)

      assert {:error, "Something on your machine already listens on port " <> _} =
               start(port, deliver)
    end

    test "a connection with no request, or one that isn't a GET, doesn't count", %{
      port: port,
      deliver: deliver
    } do
      assert {:ok, _pid} = start(port, deliver)

      # A browser's preconnect: a connection, and nothing sent on it.
      {:ok, idle} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      assert Req.post!("http://127.0.0.1:#{port}/?code=x", body: "", retry: false).status == 405
      refute_received {:delivered, _}

      assert Req.get!("http://127.0.0.1:#{port}/?code=y", retry: false).status == 200
      assert_receive {:delivered, "/?code=y"}
      :gen_tcp.close(idle)
    end

    test "what the VM says goes on MWT's page, never the VM's own", %{port: port} do
      assert {:ok, _pid} =
               start(port, fn _target ->
                 {:error, "Nothing listens on port 1 in the VM any more."}
               end)

      response = Req.get!("http://127.0.0.1:#{port}/?code=z", retry: false)
      assert response.status == 502
      assert response.body =~ "Nothing listens on port 1 in the VM any more."
      assert_receive {:browser_callback, :ask, {:came, "/?code=z", {:error, _}}}

      port = free_port()
      assert {:ok, _pid} = start(port, fn _target -> {:ok, 400} end)

      assert Req.get!("http://127.0.0.1:#{port}/?error=access_denied", retry: false).body =~
               "answered 400"
    end

    test "it stops listening at its time, and with its owner", %{port: port, deliver: deliver} do
      assert {:ok, _pid} = start(port, deliver, timeout: 50)
      assert_receive {:browser_callback, :ask, :timeout}
      assert_closed(port)

      port = free_port()
      owner = spawn(fn -> receive do: (:stop -> :ok) end)

      assert {:ok, pid} =
               Callback.start(
                 port: port,
                 host: "127.0.0.1",
                 deliver: deliver,
                 owner: owner,
                 id: :ask
               )

      ref = Process.monitor(pid)
      send(owner, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      assert_closed(port)
    end
  end

  defp start(port, deliver, opts \\ []),
    do:
      Callback.start(
        [port: port, host: "127.0.0.1", deliver: deliver, owner: self(), id: :ask] ++ opts
      )

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp assert_closed(port),
    do: assert({:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, port, []))
end
