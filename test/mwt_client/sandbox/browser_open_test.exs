defmodule MWTClient.Sandbox.BrowserOpenTest do
  @moduledoc """
  A page opened from the VM, end to end: what a program runs there
  (MWT's xdg-open, which BROWSER names), the card, your decision, the page
  opening here, and a login's way back to the program in the VM.
  """
  use MWTClient.MwtCommandCase, async: true

  alias MWTClient.Sandbox
  alias MWTClient.StandIns

  @priv Path.expand("../../../priv/sandbox", __DIR__)

  # As in the VM's /mnt/mwt/bin: MWT's xdg-open beside mwt.
  setup context do
    File.cp!(Path.join(@priv, "mwt-xdg-open"), Path.join(context.bin, "xdg-open"))
    File.cp!(Path.join(@priv, "mwt-cli"), Path.join(context.bin, "mwt"))
    for name <- ["xdg-open", "mwt"], do: File.chmod!(Path.join(context.bin, name), 0o755)

    test = self()

    StandIns.on_browser(context.username, fn url ->
      send(test, {:opened, url})
      :ok
    end)

    :ok
  end

  test "a program that opens a browser asks, says nothing on its stdout, and the page opens once allowed",
       context do
    url = "https://docs.example/guide?x=1"

    # What a program runs, with its protocol on stdout and stdin: nothing
    # read there, nothing written.
    {stdout, stderr, 0} = xdg_open(context, url)
    assert stdout == ""
    assert stderr =~ "Asked the user to open docs.example in their browser, as ask tool-"

    card = open_card(context.username)
    assert card.grant_id == "browser"
    assert card.title == "Open docs.example in your browser"
    assert {"URL", url} in card.facts
    assert card.pattern == nil
    refute_received {:opened, _}

    assert :ok = Sandbox.decide(context.username, card.id, :allow_once)
    assert_receive {:opened, ^url}

    assert {"It opened in the user's browser.\n", 0} =
             until_settled(context, card.id, &(&1 =~ "opened"))
  end

  test "a login's way back reaches the program in the VM: its address only, and MWT's page here",
       context do
    test = self()
    port = free_port()

    StandIns.put_guest(context.username, %{
      run: fn words, _seconds, _max ->
        send(test, {:in_vm, words})
        {:ok, "200\n", 0}
      end
    })

    redirect = URI.encode_www_form("http://127.0.0.1:#{port}/")
    url = "https://accounts.example/o/auth?redirect_uri=#{redirect}&state=s1"

    assert {output, 0} = mwt(context, ["open", url])
    assert output =~ "A sign-in there comes back to port #{port} here"

    card = open_card(context.username)
    assert Enum.any?(card.facts, &match?({"Comes back", "to port " <> _}, &1))
    assert card.tool.words == "a login, which comes back to the VM"

    # Nothing listens before the user allows it.
    assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, port, [])

    assert :ok = Sandbox.decide(context.username, card.id, :allow_once)
    assert_receive {:opened, ^url}

    response =
      Req.get!("http://127.0.0.1:#{port}/?state=s1&code=4%2F0A",
        headers: [{"cookie", "_mwt_client_key=yours"}],
        retry: false
      )

    assert response.status == 200
    assert response.body =~ "Back to the VM"

    assert_receive {:in_vm, ["python3", "-I", "-c", _script, vm_url]}
    assert vm_url == "http://127.0.0.1:#{port}/?state=s1&code=4%2F0A"

    assert {text, 0} = until_settled(context, card.id, &(&1 =~ "came back"))
    assert text =~ "the sign-in came back to port #{port} here, which answered 200"

    # The activity log shows what went into the VM: the request whole, as
    # the program there got it, and what it answered.
    assert %{details: details} = came_back_event(context.username, "came back to port")
    assert %{rows: rows} = Enum.find(details, &(&1.title == "What came back"))
    assert {"Request", {:code, "GET " <> ^vm_url}} = List.keyfind(rows, "Request", 0)

    assert {"Answered", {:text, "200, by the program on port " <> _}} =
             List.keyfind(rows, "Answered", 0)
  end

  test "what opens is what the card shows: the URL as MWT read it", context do
    {_stdout, _stderr, 0} = xdg_open(context, "https://docs.example/a\\b?q=[1]|{x}")
    read = "https://docs.example/a%5Cb?q=%5B1%5D%7C%7Bx%7D"

    card = open_card(context.username)
    assert {"URL", read} in card.facts
    assert :ok = Sandbox.decide(context.username, card.id, :allow_once)
    assert_receive {:opened, ^read}
  end

  test "a way back whose listener ends without saying how ends the wait, and says so",
       context do
    port = free_port()

    StandIns.put_guest(context.username, %{
      run: fn _words, _seconds, _max -> raise "the listener ends here" end
    })

    redirect = URI.encode_www_form("http://127.0.0.1:#{port}/")

    assert {_output, 0} =
             mwt(context, ["open", "https://accounts.example/o/auth?redirect_uri=#{redirect}"])

    card = open_card(context.username)
    assert :ok = Sandbox.decide(context.username, card.id, :allow_once)
    assert_receive {:opened, _url}

    # Passing it on, the listener dies: the browser gets MWT's page, and
    # the ask doesn't wait until MWT locks.
    assert Req.get!("http://127.0.0.1:#{port}/?code=x", retry: false).status == 410
    assert {text, 1} = until_settled(context, card.id, &(&1 =~ "stopped listening"))
    assert text =~ "MWT stopped listening on port #{port}"
  end

  test "a login's way back that didn't reach the VM still shows what MWT tried to pass on",
       context do
    port = free_port()
    StandIns.put_guest(context.username, %{run: fn _words, _seconds, _max -> {:ok, "", 1} end})

    redirect = URI.encode_www_form("http://localhost:#{port}/cb")

    assert {_output, 0} =
             mwt(context, ["open", "https://accounts.example/o/auth?redirect_uri=#{redirect}"])

    card = open_card(context.username)
    assert :ok = Sandbox.decide(context.username, card.id, :allow_once)
    assert_receive {:opened, _url}

    assert Req.get!("http://127.0.0.1:#{port}/cb?error=access_denied", retry: false).status == 502
    assert {_text, 1} = until_settled(context, card.id, &(&1 =~ "didn't reach"))

    assert %{details: details} = came_back_event(context.username, "didn't reach port")
    assert %{rows: rows} = Enum.find(details, &(&1.title == "What came back"))

    assert {"Request", {:code, "GET http://localhost:#{port}/cb?error=access_denied"}} ==
             List.keyfind(rows, "Request", 0)

    assert {"Not passed on", {:text, "Nothing listens on port #{port} in the VM any more."}} ==
             List.keyfind(rows, "Not passed on", 0)
  end

  test "a page MWT doesn't open is refused before anything asks", context do
    assert {output, 1} = mwt(context, ["open", "file:///etc/passwd"])
    assert output =~ "MWT opens only http and https URLs"

    # On the user's machine, loopback is their own programs.
    assert {output, 1} = mwt(context, ["open", "http://127.0.0.1:4000/tools/sandbox"])
    assert output =~ "That URL is on loopback"

    assert {output, 1} = mwt(context, ["open", "http://%31%32%37.0.0.1:4111/"])
    assert output =~ "MWT doesn't open URLs with % in their site"

    assert {output, 1} = mwt(context, ["open", "http://0x0:4111/"])
    assert output =~ "That URL is on loopback"

    two =
      "https://login.example/?redirect_uri=http://127.0.0.1:1/&redirect_uri=http://127.0.0.1:2/"

    assert {output, 1} = mwt(context, ["open", two])
    assert output =~ "more than one redirect_uri"

    assert {output, 1} = mwt(context, ["open", "--version"])
    assert output =~ "use mwt open URL"

    assert Enum.filter(Sandbox.snapshot(context.username).waiting, &(&1.kind == :tool)) == []
  end

  test "every open asks: no allowance lets one through, and its card takes none", context do
    {_stdout, _stderr, 0} = xdg_open(context, "https://docs.example/a")
    card = open_card(context.username)

    for scope <- [:all, :similar],
        do:
          assert(
            {:error, :bad_decision} =
              Sandbox.decide(context.username, card.id, {:allow, scope, 30})
          )

    assert {:error, _} = Sandbox.set_start(context.username, "browser", :auto)
    assert :ok = Sandbox.decide(context.username, card.id, :allow_once)
    assert_receive {:opened, "https://docs.example/a"}

    # The next open asks again.
    {_stdout, _stderr, 0} = xdg_open(context, "https://docs.example/a")
    assert open_card(context.username).id != card.id
  end

  test "off, nothing asks, and the program hears how to ask for it", context do
    assert {:ok, _grant} = Sandbox.turn_off(context.username, "browser")

    {_stdout, stderr, 1} = xdg_open(context, "https://docs.example/")
    assert stderr =~ "Browser: open URLs is off"
    assert stderr =~ "mwt request browser"
  end

  test "the VM's BROWSER and xdg-open are MWT's", %{username: username} do
    inbox = Sandbox.snapshot(username).inbox
    xdg_open = Path.join(inbox, "bin/xdg-open")
    assert File.read!(xdg_open) == File.read!(Path.join(@priv, "mwt-xdg-open"))
    assert Bitwise.band(File.stat!(xdg_open).mode, 0o111) != 0
    assert File.read!(Path.join(inbox, "profile.sh")) =~ "export BROWSER=/mnt/mwt/bin/xdg-open\n"
  end

  # MWT's xdg-open as a program runs it, its stdout and stderr apart.
  defp xdg_open(context, url) do
    err = Path.join(context.bin, "stderr-#{System.unique_integer([:positive])}")

    {stdout, status} =
      System.cmd("sh", ["-c", ~s("$0" "$1" 2>"$2"), Path.join(context.bin, "xdg-open"), url, err],
        env:
          [
            {"PATH", context.bin <> ":" <> System.get_env("PATH")},
            {"MWT_CHANNEL",
             "UNIX-CONNECT:" <> MWTClient.Sandbox.Channel.socket_path(context.username)},
            {"MWT_AGENT", "antigravity"},
            {"MWT_THREAD", nil}
          ] ++ Enum.map(MWTClient.Sandbox.Agents.variables(), &{&1, nil}),
        cd: context.project
      )

    {stdout, File.read!(err), status}
  end

  # The event that says how a login's way back went (its summary has
  # `words`), opened as the activity log opens it.
  defp came_back_event(username, words) do
    event =
      Enum.find(Sandbox.events(username), &(&1.summary =~ words)) ||
        flunk("no event says #{words}")

    Sandbox.event(username, event.id)
  end

  defp open_card(username),
    do: waiting(username, &(&1.kind == :tool and &1.tool[:tool] == "mwt open"))

  # What mwt wait says, once it says what `done?` looks for.
  defp until_settled(context, id, done?) do
    Enum.find_value(1..300, fn _ ->
      {text, status} = mwt(context, ["wait", id, "--wait", "1"])
      if done?.(text), do: {text, status}, else: Process.sleep(10) && nil
    end) || flunk("mwt wait #{id} never said it")
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
