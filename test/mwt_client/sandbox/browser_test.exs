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

      # After the site, what browsers take and the RFC doesn't is read,
      # and the URL as read is the one the card shows and opens.
      assert {:ok,
              %{
                url:
                  "https://a.example/p?q=%7B%22x%22:%5B1%5D%7D&redirect_uri=http://%5B::1%5D:9/",
                site: "a.example",
                callback: %{host: "::1", port: 9}
              }} =
               Browser.parse(~s(https://a.example/p?q={"x":[1]}&redirect_uri=http://[::1]:9/))

      assert {:ok, %{url: "https://a.example/a%5Cb%7Cc%5E"}} =
               Browser.parse("https://a.example/a\\b|c^")
    end

    test "with % in its site is refused: a browser decodes it" do
      for host <-
            ~w(%31%32%37.0.0.1 localhos%74 %6c%6f%63%61%6c%68%6f%73%74 %30 127%2E0%2E0%2E1 127.0.0.1%2e example.co%6d) do
        assert {:error, "MWT doesn't open URLs with % in their site" <> _} =
                 Browser.parse("http://#{host}:4111/"),
               host
      end
    end

    test "on loopback is refused, in every form a browser reads it" do
      for host <-
            ~w(localhost LOCALHOST. app.localhost 127.0.0.1 127.1 0x7f.0.0.1 2130706433 0.0.0.0 [::1] [::] [::ffff:127.0.0.1]) ++
              ~w(0 0x0 0X0 0x 0x00.0 0x.0x.0x.0x 00 0.0 0.1.2.3 0177.0.0.1 0x7f000001 017700000001 127.000.000.001 0x7F.1 127.0.0.1. 127.0.0.1.. 0x0.) ++
              ~w([0:0:0:0:0:0:0:1] [::ffff:7f00:1] [::ffff:0.0.0.0]) do
        assert {:error, "That URL is on loopback" <> _} = Browser.parse("http://#{host}:4111/"),
               host
      end

      # What ends in a number and isn't an address, a browser refuses too.
      for host <-
            ~w(1.2.3.4.5 256.0.0.1 1.2.3.0x100 4294967296 0x100000000 09 example.123 foo.0x 127..1),
          do:
            assert(
              {:error, "That isn't a URL MWT can read."} = Browser.parse("http://#{host}/"),
              host
            )

      # Names, even ones whose DNS answers loopback, and other addresses.
      for host <-
            ~w(localhost.example.com 127.0.0.1.nip.io localtest.me 0x7f.example 0x0g 1.2.3.4 0x1.2.3.4 128.0.0.1 [2001:db8::1]),
          do: assert({:ok, _} = Browser.parse("https://#{host}/"), host)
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

    test "more than one redirect_uri is refused: the provider may take another than MWT listens for" do
      for query <- [
            "redirect_uri=http://127.0.0.1:1/&redirect_uri=http://127.0.0.1:2/",
            "redirect_uri=https://login.example/done&redirect_uri=http://127.0.0.1:2/",
            "redirect%5Furi=http://127.0.0.1:1/&redirect_uri=http://127.0.0.1:2/",
            "redirect_uri=%zz&redirect_uri=http://127.0.0.1:2/&x=%zz"
          ] do
        assert {:error, "That URL has more than one redirect_uri" <> _} =
                 Browser.parse("https://login.example/auth?#{query}"),
               query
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

    test "for a redirect to localhost or [::1], a port in use on ::1 is in use", %{
      port: port,
      deliver: deliver
    } do
      # A browser sent to localhost may try [::1] first, and reach the
      # program there. Where this machine has no ::1, nothing to check.
      with {:ok, taken} <- :gen_tcp.listen(port, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}]) do
        on_exit(fn -> :gen_tcp.close(taken) end)

        for host <- ["localhost", "::1"] do
          assert {:error, "Something on your machine already listens on port " <> _} =
                   start(port, deliver, host: host),
                 host
        end

        # Nothing left listening on 127.0.0.1, which a redirect to it
        # still takes: a browser sent there never goes to ::1.
        assert_closed(port)
        assert {:ok, _pid} = start(port, deliver)
      end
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
        Keyword.merge(
          [port: port, host: "127.0.0.1", deliver: deliver, owner: self(), id: :ask],
          opts
        )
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
