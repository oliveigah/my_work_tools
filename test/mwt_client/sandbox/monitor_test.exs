defmodule MWTClient.Sandbox.MonitorTest do
  # The guest and /proc in the application's environment are global.
  use ExUnit.Case, async: false

  alias MWTClient.Sandbox.{Monitor, Server, Sockets}
  alias MWTClient.Sandbox.Monitor.Host
  alias MWTClient.Sandbox.Server.Machine
  alias MWTClient.Vault.Store

  @started ~U[2026-11-14 10:00:00Z]

  setup context do
    identity = MWTClient.VaultHelpers.unlocked_identity("monitor")
    test = self()

    # Stands in for the VM: each exec waits for the test to answer it.
    guest = %{
      exec: fn words ->
        send(test, {:exec, self(), words})

        receive do
          {:answer, answer} -> answer
        after
          5_000 -> {:error, "the test didn't answer"}
        end
      end
    }

    proc_root = Path.join(context.tmp_dir, "proc")
    File.mkdir_p!(proc_root)
    Application.put_env(:mwt_client, Monitor, guest: guest, proc_root: proc_root)
    on_exit(fn -> Application.delete_env(:mwt_client, Monitor) end)
    :ok = Phoenix.PubSub.subscribe(MWTClient.PubSub, Server.topic(identity.username))

    Map.merge(identity, %{monitor: Store.whereis(Monitor, identity.username), proc: proc_root})
  end

  @moduletag :tmp_dir

  # 256 free pages of 4 KiB in pieces the VM doesn't report: 1 MiB, when
  # the VM reports free memory at all (`reporting`, its order).
  defp output(busy, uptime, reporting \\ "9") do
    """
    @stat
    cpu  #{busy} 0 0 #{10_000 - busy + uptime * 100} 0 0 0 0 0 0
    cpu0 0 0 0 0 0 0 0 0 0 0
    @uptime
    #{uptime}.00 0.00
    @loadavg
    0.10 0.20 0.30 1/50 99
    @meminfo
    MemTotal:        1000000 kB
    MemFree:          500000 kB
    MemAvailable:     800000 kB
    Buffers:               0 kB
    Cached:           200000 kB
    Shmem:                 0 kB
    SReclaimable:          0 kB
    @buddy
    Node 0, zone   Movable    256    0    0    0    0    0    0    0    0    0    8
    @reporting
    #{reporting}
    @net
      eth0: #{uptime * 10} 0 0 0 0 0 0 0 #{uptime * 20} 0 0 0 0 0 0 0
    @df
    /dev/vde 1000 100 900 10% /work
    @conf
    4096
    100
    @procs
    1\t#{busy}\t0\t10\t1\tinit
    @end
    """
  end

  defp vm(username, status, started_at \\ @started) do
    pid = Store.whereis(Server, username)

    :sys.replace_state(
      pid,
      &%{&1 | vm: %{&1.vm | exists?: true, status: status, started_at: started_at}}
    )
  end

  # A tick, the exec it makes answered, and the result taken in.
  defp sample(monitor, answer) do
    send(monitor, :tick)
    assert_receive {:exec, task, ["sh", "-c", _script, "mwt-monitor", "/proc"]}
    send(task, {:answer, answer})
    settle(monitor)
  end

  # Waits for the sampling task, then for the monitor to take its result.
  defp settle(monitor) do
    case :sys.get_state(monitor) do
      %{task: %Task{pid: pid}} ->
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
        :sys.get_state(monitor)

      state ->
        state
    end
  end

  # Waits for giving memory back to end, then for the monitor to take its result.
  defp reclaimed(monitor) do
    case :sys.get_state(monitor) do
      %{reclaiming: %{task: %Task{pid: pid}}} ->
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
        :sys.get_state(monitor)

      state ->
        state
    end
  end

  @reclaim ["sh", "-c", MWTClient.Sandbox.MemoryControl.reclaim_script(), "mwt-reclaim"]

  test "is empty at first, and for a locked identity", %{username: username} do
    assert Monitor.snapshot(username) == %{
             latest: nil,
             history: [],
             error: nil,
             interval_ms: 5_000,
             reclaim: %{running: false, last: nil}
           }

    assert Monitor.snapshot("nobody-unlocked").latest == nil
  end

  test "reads nothing while the VM isn't running", %{username: username, monitor: monitor} do
    send(monitor, :tick)
    settle(monitor)

    refute_received {:exec, _, _}
    refute_received {:sandbox_monitor, _}
    assert Monitor.snapshot(username).latest == nil
  end

  test "samples a running VM, with rates from the second sample on",
       %{username: username, monitor: monitor} do
    vm(username, :running)

    sample(monitor, {:ok, output(1_000, 100)})
    assert_received {:sandbox_monitor, %{latest: first, history: [_], error: nil}}
    assert first.cpu == nil
    assert first.cpus == 1
    assert first.memory.used == 300_000 * 1024
    assert first.host == nil

    sample(monitor, {:ok, output(1_250, 105)})
    assert_received {:sandbox_monitor, %{latest: second, history: [one, two]}}
    # 500 more ticks, 250 of them busy.
    assert second.cpu == 50.0
    assert second.network.rx_rate == 10.0
    assert [%{name: "init", cpu: 50.0}] = second.processes
    assert {one.cpu, two.cpu} == {nil, 50.0}

    assert Monitor.snapshot(username) == %{
             latest: second,
             history: [one, two],
             error: nil,
             interval_ms: 5_000,
             reclaim: %{running: false, last: nil}
           }
  end

  test "gives memory back when asked, one at a time, while samples go on",
       %{username: username, monitor: monitor} do
    assert Monitor.reclaim(username) == {:error, :vm_not_running}

    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100)})
    assert_received {:sandbox_monitor, %{latest: %{memory: %{scattered: 1_048_576}}}}

    assert Monitor.reclaim(username) == :ok
    assert_receive {:exec, task, @reclaim}
    assert_received {:sandbox_monitor, %{reclaim: %{running: true, last: nil}}}
    assert Monitor.reclaim(username) == {:error, :running}

    sample(monitor, {:ok, output(1_250, 105)})
    assert %{latest: %{cpu: 50.0}} = Monitor.snapshot(username)

    # The guest's cache, in KiB, before and after.
    send(task, {:answer, {:ok, "9000 5000\n"}})
    reclaimed(monitor)

    assert_received {:sandbox_monitor,
                     %{
                       reclaim: %{
                         running: false,
                         last: %{scattered: 1_048_576, cache: 4_096_000, error: nil}
                       }
                     }}

    assert %{reclaim: %{last: %{at: %DateTime{}}}} = Monitor.snapshot(username)

    # Once done, it can be asked again.
    assert Monitor.reclaim(username) == :ok
    assert_receive {:exec, task, @reclaim}
    send(task, {:answer, {:ok, "5000 5000\n"}})
    reclaimed(monitor)
    assert %{reclaim: %{last: %{cache: 0}}} = Monitor.snapshot(username)
  end

  test "isn't asked to give back memory from a VM that reports no free memory",
       %{username: username, monitor: monitor} do
    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100, "")})

    assert %{latest: %{memory: %{scattered: nil}}} = Monitor.snapshot(username)
    assert Monitor.reclaim(username) == {:error, :not_reported}
    refute_received {:exec, _, @reclaim}
  end

  test "a failure to give memory back is kept, until the VM starts again",
       %{username: username, monitor: monitor} do
    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100)})

    assert Monitor.reclaim(username) == :ok
    assert_receive {:exec, task, @reclaim}

    send(
      task,
      {:answer, {:error, "mwt-reclaim: 10: cannot create /proc/sys/vm/compact_memory", 1}}
    )

    reclaimed(monitor)

    assert %{reclaim: %{running: false, last: %{cache: nil, error: "mwt-reclaim: " <> _}}} =
             Monitor.snapshot(username)

    sample(monitor, {:ok, output(1_250, 105)})
    assert %{reclaim: %{last: %{error: "mwt-reclaim: " <> _}}} = Monitor.snapshot(username)

    vm(username, :running, DateTime.add(@started, 3_600))
    sample(monitor, {:ok, output(1_500, 110)})
    assert %{reclaim: %{running: false, last: nil}} = Monitor.snapshot(username)
  end

  test "a VM started again starts its rates again", %{username: username, monitor: monitor} do
    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100)})
    sample(monitor, {:ok, output(1_250, 105)})

    vm(username, :running, DateTime.add(@started, 3_600))
    sample(monitor, {:ok, output(1_500, 110)})

    assert %{latest: %{cpu: nil}, history: [_, _, _]} = Monitor.snapshot(username)
  end

  test "a failure is kept until a sample succeeds", %{username: username, monitor: monitor} do
    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100)})

    sample(monitor, {:error, "msb exec failed"})
    assert_received {:sandbox_monitor, %{error: "msb exec failed", latest: %{}}}

    sample(monitor, {:ok, "cut sh"})
    assert %{error: "Reading the VM failed: cut sh"} = Monitor.snapshot(username)

    sample(monitor, {:ok, output(1_250, 105)})
    assert %{error: nil, latest: %{cpu: 50.0}} = Monitor.snapshot(username)
  end

  test "a tick while a sample runs is skipped", %{username: username, monitor: monitor} do
    vm(username, :running)
    send(monitor, :tick)
    assert_receive {:exec, task, _}

    send(monitor, :tick)
    send(monitor, :tick)
    _ = :sys.get_state(monitor)
    refute_received {:exec, _, _}

    send(task, {:answer, {:ok, output(1_000, 100)}})
    settle(monitor)
    assert %{latest: %{}, history: [_]} = Monitor.snapshot(username)
  end

  test "a stopped VM has no latest sample; its history stays",
       %{username: username, monitor: monitor} do
    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100)})
    assert_received {:sandbox_monitor, _}

    vm(username, :stopped, nil)
    send(monitor, :tick)
    settle(monitor)

    refute_received {:exec, _, _}
    assert_received {:sandbox_monitor, %{latest: nil, history: [_]}}
  end

  test "a VM that stops without MWT stopping it is logged with its last minutes and where its record is",
       %{username: username, monitor: monitor} do
    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100)})
    sample(monitor, {:ok, output(1_250, 105)})

    server = :sys.get_state(Store.whereis(Server, username))
    result = Machine.finished(server, :check, %{status: {:ok, :stopped}, image?: true})

    assert [event | _] = result.recent_events
    assert event.outcome == :vm
    assert event.summary =~ "The VM stopped without MWT stopping it, after "
    said = inspect(event.details, limit: :infinity, printable_limit: :infinity)

    assert said =~ "/cache/mwt/boots"
    assert said =~ Sockets.host_dir(username)
    assert said =~ "used 292 MiB, cache 195 MiB, available 781 MiB of 976 MiB"
    assert said =~ "init (1): 0 MiB, 50.0% CPU"
    # A line a sample, under the names of its columns.
    assert said =~ ~r/time +cpu % +used +cache +free +total +asked +host free/
    assert said =~ ~r/\d\d:\d\d:\d\d +- +292 +195 +781 +976 +- +-/
    assert said =~ ~r/\d\d:\d\d:\d\d +50\.0 +292 +195 +781 +976 +- +-/

    # A stop MWT is making is no crash.
    stopping = %{server | vm: %{server.vm | busy: :stop}}
    after_stop = Machine.finished(stopping, :check, %{status: {:ok, :stopped}, image?: true})
    assert Map.get(after_stop, :recent_events) == Map.get(server, :recent_events)
  end

  test "what the VM costs this machine, from its bubble down",
       %{username: username, monitor: monitor, proc: proc} do
    stat = fn pid, ppid, ticks, rss ->
      File.mkdir_p!(Path.join(proc, "#{pid}"))

      File.write!(
        Path.join([proc, "#{pid}", "stat"]),
        "#{pid} (vm (x)) S #{ppid} 1 1 0 -1 0 0 0 0 0 #{ticks} 0 0 0 20 0 1 0 #{pid} 0 #{rss} 0\n"
      )
    end

    stat.(700, 1, 10, 100)
    stat.(701, 700, 20, 1_000)
    stat.(800, 1, 999, 99_999)

    Sockets.ensure_host!(username)
    pid_file = Sockets.host_path(username, "bubble.pid")
    File.write!(pid_file, "700\n")
    on_exit(fn -> File.rm(pid_file) end)

    vm(username, :running)
    sample(monitor, {:ok, output(1_000, 100)})

    %{page_size: page} = Host.constants()
    assert %{latest: %{host: %{rss: rss, cpu: nil, cores: cores}}} = Monitor.snapshot(username)
    assert rss == 1_100 * page
    assert cores == Host.cores()

    stat.(701, 700, 520, 1_000)
    sample(monitor, {:ok, output(1_250, 105)})

    assert %{latest: %{host: %{cpu: cpu}}, history: [_, %{host_cpu: cpu}]} =
             Monitor.snapshot(username)

    assert cpu > 0
  end
end
