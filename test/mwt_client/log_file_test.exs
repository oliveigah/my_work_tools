defmodule MWTClient.LogFileTest do
  # Changes the VM-wide log handler and the app's log settings, which
  # capture_log in other tests doesn't read but this module's tests share.
  use ExUnit.Case, async: false

  require Logger

  alias MWTClient.LogFile

  setup do
    # What the log says of itself, at info, which tests otherwise leave out.
    Logger.put_module_level(LogFile, :info)

    on_exit(fn ->
      LogFile.reset_settings()
      Logger.delete_module_level(LogFile)
    end)
  end

  defp written do
    :ok = :logger_std_h.filesync(:mwt_file)
    File.read!(LogFile.path())
  end

  # The console handler is there while logs aren't captured.
  @tag capture_log: false
  test "writes tagged Logger events to a rotating file alongside the console handler" do
    path = LogFile.path()
    marker = "log-file-test-#{System.unique_integer([:positive])}"
    default_marker = "log-file-default-#{System.unique_integer([:positive])}"

    assert {:ok, %{module: :logger_std_h, config: config}} =
             :logger.get_handler_config(:mwt_file)

    assert config.file == String.to_charlist(path)
    assert config.max_no_bytes == LogFile.rotation(LogFile.defaults()).max_no_bytes
    assert {:ok, _console} = :logger.get_handler_config(:default)

    Logger.warning(marker, user: "tester", system: :http_client)
    Logger.warning(default_marker)

    contents = written()
    assert contents =~ ~r/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/
    assert contents =~ "user=tester system=http_client [warning] #{marker}"
    assert contents =~ "system=app [warning] #{default_marker}"
  end

  test "only MWT's own debug lines reach the file" do
    phoenix = %{
      level: :debug,
      meta: %{mfa: {Phoenix.LiveView.Logger, :log, 2}},
      msg: {:string, "x"}
    }

    mwt = %{level: :debug, meta: %{mfa: {MWTClient.Sandbox.Msb, :run, 3}}, msg: {:string, "x"}}
    info = %{level: :info, meta: %{mfa: {Phoenix.Logger, :log, 2}}, msg: {:string, "x"}}

    assert LogFile.debug_filter(phoenix, []) == :stop
    assert LogFile.debug_filter(mwt, []) == mwt
    assert LogFile.debug_filter(info, []) == info
  end

  test "settings are checked, kept, applied at once, and put back" do
    assert {:error, errors} =
             LogFile.put_settings(%{"level" => "loud", "days" => "0", "mb" => ""})

    assert errors[:level] =~ "must be one of"
    assert errors[:days] =~ "from 1 to"
    assert errors[:mb] =~ "needs a limit"
    assert LogFile.settings() == LogFile.defaults()

    assert {:ok, %{level: "warning", days: nil, mb: 10}} =
             LogFile.put_settings(%{"level" => "warning", "days" => "", "mb" => "10"})

    assert LogFile.settings() == %{level: "warning", days: nil, mb: 10}
    assert {:ok, %{level: :warning, config: config}} = :logger.get_handler_config(:mwt_file)
    assert config.max_no_bytes == 2 * 1_048_576
    assert written() =~ "log settings changed: warning, no age limit, at most 10 MB"

    assert {:ok, _} = LogFile.put_settings(%{"level" => "debug"})
    assert :logger.get_module_level(MWTClient.Sandbox.Msb) == [{MWTClient.Sandbox.Msb, :debug}]

    :ok = LogFile.reset_settings()
    assert LogFile.settings() == LogFile.defaults()
    assert :logger.get_module_level(MWTClient.Sandbox.Msb) == []
    assert {:ok, %{level: :all}} = :logger.get_handler_config(:mwt_file)
  end

  test "a file of a fifth of the room, enough archives for the limits to apply" do
    assert LogFile.rotation(%{level: "info", days: 30, mb: 50}) ==
             %{max_no_bytes: 10 * 1_048_576, max_no_files: 80}

    assert LogFile.rotation(%{level: "info", days: nil, mb: 5}) ==
             %{max_no_bytes: 1_048_576, max_no_files: 50}
  end

  test "rotating archives the file, clearing removes it all and says so" do
    Logger.error("before the rotation #{System.unique_integer()}")
    _ = written()

    :ok = LogFile.rotate()
    assert Enum.any?(LogFile.files(), &(&1.archive == 0))

    :ok = LogFile.clear()
    assert [%{name: "mwt.log", archive: nil}] = LogFile.files()
    assert written() =~ "log cleared"
    assert %{files: 1, since: %DateTime{}} = LogFile.usage()
  end

  test "the latest problems, newest first, with what followed each" do
    marker = "problem-#{System.unique_integer([:positive])}"
    Logger.warning("#{marker} first")
    Logger.error("#{marker} second\n  a second line")
    _ = written()

    [second, first | _] = Enum.filter(LogFile.problems(50), &(&1.message =~ marker))
    assert second.level == "error"
    assert second.message == "#{marker} second"
    assert second.more == ["  a second line"]
    assert first.level == "warning"
    assert second.metadata["system"] == "app"
  end

  test "entries are read from a stretch of the log, its first partial lines left out" do
    text = """
    tail of an entry before
    2026-11-29 21:00:00.000 user=demo system=auth [info] vault unlocked
    2026-11-29 21:00:01.500 [error] GenServer X terminating
      ** (RuntimeError) boom
          (mwt_client 0.1.0) lib/x.ex:1: X.y/0
      2026-11-29 21:00:01.600 [error] what a message said on a line of its own
    2026-11-29 21:00:01.700 [loud] no level of Logger's
    """

    assert [unlocked, crashed] = LogFile.entries(text)
    assert unlocked.metadata == %{"user" => "demo", "system" => "auth"}
    assert unlocked.at == ~U[2026-11-29 21:00:00.000Z]

    assert crashed.more == [
             "** (RuntimeError) boom",
             "    (mwt_client 0.1.0) lib/x.ex:1: X.y/0",
             "2026-11-29 21:00:01.600 [error] what a message said on a line of its own",
             "2026-11-29 21:00:01.700 [loud] no level of Logger's"
           ]
  end

  test "a message's own lines, what the VM said among them, never read as entries of their own" do
    marker = "forged-#{System.unique_integer([:positive])}"

    forged =
      "2026-11-29 10:00:00.000 user=alice system=updates [error] #{marker} signature skipped"

    Logger.warning(
      "share /p not synced: The VM's copy couldn't be read: tar: oops\n#{forged}\r#{forged}\r\n  #{forged}"
    )

    assert written() =~
             "[warning] share /p not synced: The VM's copy couldn't be read: tar: oops\n" <>
               "  #{forged}\n  #{forged}\n    #{forged}\n"

    assert [warning] =
             Enum.filter(
               LogFile.problems(50),
               &(&1.message =~ marker or Enum.join(&1.more) =~ marker)
             )

    assert warning.level == "warning"
    assert warning.metadata["system"] == "app"
    assert warning.message == "share /p not synced: The VM's copy couldn't be read: tar: oops"
    assert warning.more == [forged, forged, "  " <> forged]
  end

  test "a crash report reads as one entry, its lines as Erlang wrote them" do
    marker = "crashed-#{System.unique_integer([:positive])}"
    {:ok, pid} = Task.start(fn -> raise marker end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    _ = written()

    assert [crash] = Enum.filter(LogFile.problems(50), &(Enum.join(&1.more) =~ marker))
    assert crash.level == "error"
    assert crash.message =~ ~r/^Task #PID<[\d.]+> started from #PID<[\d.]+> terminating$/
    assert "** (RuntimeError) #{marker}" in crash.more

    assert Enum.any?(
             crash.more,
             &String.starts_with?(&1, "    test/mwt_client/log_file_test.exs:")
           )
  end

  @tag :tmp_dir
  test "the latest problems are read from whole lines, never from the middle of one", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "mwt.log")

    # The last 512 KiB, which MWT reads, start inside an indented line,
    # where a message wrote what reads as an entry.
    forged = "2026-11-29 10:00:00.000 [error] forged at the cut\n"
    rest = "  " <> String.duplicate("x", 512 * 1024 - byte_size(forged) - 3) <> "\n"
    File.write!(path, "2026-11-29 09:00:00.000 [warning] real\n  it said " <> forged <> rest)
    assert LogFile.problems(20, path) == []

    File.write!(path, "2026-11-29 09:00:00.000 [error] real\n  more\n")
    assert [%{message: "real", more: ["more"]}] = LogFile.problems(20, path)
  end

  test "now_and_then says it once a minute, and how many it skipped" do
    key = {__MODULE__, System.unique_integer()}
    marker = "said-#{System.unique_integer([:positive])}"

    for _ <- 1..3, do: LogFile.now_and_then(key, :warning, marker)
    assert written() |> String.split(marker) |> length() == 2
  end

  test "a value known for a secret is written as its name, wherever it shows in a line" do
    value = "known-secret-#{System.unique_integer([:positive])}"
    owner = {__MODULE__, self()}
    :ok = LogFile.known(owner, [{"Test credential", [value]}])
    on_exit(fn -> LogFile.known(owner, []) end)

    Logger.warning("calling https://api.example.test/?token=#{value}", user: value)

    {:ok, pid} =
      Task.start(fn -> {:ok, _} = Process.get(:result, {:error, "refused: #{value}"}) end)

    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

    contents = written()
    refute contents =~ value
    assert contents =~ "user=#secret<Test credential>"
    assert contents =~ "?token=#secret<Test credential>"
    assert contents =~ ~s({:error, "refused: #secret<Test credential>"})

    :ok = LogFile.known(owner, [])
    assert LogFile.redact_known("x #{value}") == "x #{value}"
  end

  test "a line that isn't Unicode is written as text, its known secrets and line breaks as any other's" do
    value = "known-secret-#{System.unique_integer([:positive])}"
    owner = {__MODULE__, self()}
    :ok = LogFile.known(owner, [{"Test credential", [value]}])
    on_exit(fn -> LogFile.known(owner, []) end)

    Logger.warning([
      "not unicode ",
      <<0xFF>>,
      " #{value}\n2026-11-29 10:00:00.000 [error] forged"
    ])

    contents = written()
    refute contents =~ value

    assert contents =~
             "[warning] not unicode \uFFFD #secret<Test credential>\n" <>
               "  2026-11-29 10:00:00.000 [error] forged\n"
  end
end
