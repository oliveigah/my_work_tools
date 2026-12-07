defmodule MWTClientWeb.SandboxMonitorLiveTest do
  use MWTClientWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias MWTClientWeb.SandboxLive.Monitor

  @gib 1024 * 1024 * 1024
  @until ~U[2026-11-14 12:10:00.000Z]

  defp at(seconds_before), do: DateTime.add(@until, -seconds_before, :second)

  defp process(pid, name, cpu, rss), do: %{pid: pid, name: name, cpu: cpu, rss: rss}

  defp sample(overrides \\ %{}) do
    Map.merge(
      %{
        at: @until,
        cpus: 12,
        cpu: 23.4,
        load: {0.51, 0.25, 0.09},
        memory: %{total: 24 * @gib, used: 3 * @gib, cache: div(@gib, 2), available: 20 * @gib},
        disks: [
          %{name: :work, mount: "/work", size: 64 * @gib, used: @gib, host_used: 2 * @gib},
          %{name: :home, mount: "/root", size: 16 * @gib, used: 14 * @gib, host_used: @gib},
          %{name: :cache, mount: "/cache", size: 10 * @gib, used: 10 * @gib - 1, host_used: nil}
        ],
        network: %{rx_rate: 1_200_000.0, tx_rate: 40_000.0, rx_total: 3 * @gib, tx_total: @gib},
        processes: for(n <- 1..8, do: process(n, "proc-#{n}", 100.0 - n * 10, n * 1_000_000)),
        processes_by_memory:
          for(n <- 1..8, do: process(100 + n, "big-#{n}", 1.0, (9 - n) * @gib)),
        host: %{rss: 2 * @gib + div(@gib, 2), cpu: 12.5, cores: 16}
      },
      overrides
    )
  end

  defp history do
    # Two minutes of samples, a stop of a minute, then the last minute.
    for s <- Enum.to_list(300..180//-5) ++ Enum.to_list(60..0//-5) do
      %{
        at: at(s),
        cpu: s / 10,
        mem_used: 3 * @gib,
        mem_cache: @gib,
        host_rss: 2 * @gib,
        host_cpu: 5.0,
        rx_rate: 1000.0,
        tx_rate: 10.0
      }
    end
  end

  defp snapshot(latest, error \\ nil),
    do: %{latest: latest, history: history(), error: error, interval_ms: 5000}

  defp card(assigns) do
    html = render_component(&Monitor.card/1, assigns)
    page = LazyHTML.from_fragment(html)
    {page, fn selector -> page |> LazyHTML.query(selector) |> LazyHTML.text() end}
  end

  test "while the VM is off, it says what it will show" do
    {page, _text} = card(monitor: nil, vm: %{status: :stopped})
    assert LazyHTML.query(page, "#vm-resources-off") |> Enum.count() == 1
  end

  test "before the first sample it is measuring; a failure says why" do
    {page, _} = card(monitor: %{snapshot(nil) | history: []}, vm: %{status: :running})
    assert LazyHTML.query(page, "#vm-resources-waiting") |> Enum.count() == 1

    {_page, text} = card(monitor: snapshot(nil, "The VM isn't running."), vm: %{status: :running})
    assert text.("#vm-resources-error") =~ "The VM isn't running."
  end

  test "shows the VM inside and what it costs your machine, with ten-minute sparklines" do
    {page, text} = card(monitor: snapshot(sample()), vm: %{status: :running})

    assert text.("#vm-cpu") =~ "23%" and text.("#vm-cpu") =~ "of 12 CPUs"
    assert text.("#vm-memory") =~ "3.0 GB" and text.("#vm-memory") =~ "of 24.0 GB"
    assert text.("#vm-network") =~ "↓ 1.1 MB/s" and text.("#vm-network") =~ "↑ 39.1 KB/s"
    assert text.("#vm-host") =~ "2.5 GB" and text.("#vm-host") =~ "13% of a core"

    # A sparkline per figure, each point hoverable for its value.
    for id <- ~w(vm-cpu-spark vm-memory-spark vm-network-spark vm-host-spark),
        do: assert(LazyHTML.query(page, "##{id}[role=img]") |> Enum.count() == 1)

    assert text.("#vm-cpu-spark title") =~ "0.0% · now"

    # Disks: a meter each, nearly full and full ones said in words too.
    assert text.("#vm-disk-work") =~ "takes 2.0 GB on your machine"
    assert text.("#vm-disk-home") =~ "nearly full"
    assert text.("#vm-disk-cache") =~ "full"
    assert text.("#vm-disks") =~ "Together they take 3.0 GB on your machine"

    # The busiest six processes, by CPU.
    assert LazyHTML.query(page, "#vm-processes tbody tr") |> Enum.count() == 6
    assert text.("#vm-process-1") =~ "proc-1" and text.("#vm-process-1") =~ "90%"
  end

  test "lists processes by memory when asked, and says when the host side is unknown" do
    {page, text} =
      card(monitor: snapshot(sample(%{host: nil})), vm: %{status: :running}, by: :memory)

    assert text.("#vm-processes tbody tr:first-child") =~ "big-1"
    assert text.("#vm-host") =~ "can't see the VM's processes"
    assert LazyHTML.query(page, "#vm-host-spark") |> Enum.count() == 0
  end

  test "shows the memory target and ceiling, and explains a control failure" do
    control = %{minimum_mib: 4096, maximum_mib: 24576, target_mib: 8192, error: nil}

    {_page, text} =
      card(monitor: snapshot(sample(%{memory_control: control})), vm: %{status: :running})

    assert text.("#vm-memory-control") =~ "Target 8.0 GB"
    assert text.("#vm-memory-control") =~ "limit 24.0 GB"

    {_page, text} =
      card(
        monitor: snapshot(sample(%{memory_control: %{error: "Restart the VM"}})),
        vm: %{status: :running}
      )

    assert text.("#vm-memory-control") =~ "Restart the VM"
  end

  defp with_scattered(scattered, cold \\ 2 * @gib) do
    sample(%{
      memory: %{
        total: 24 * @gib,
        used: 3 * @gib,
        cache: div(@gib, 2),
        available: 20 * @gib,
        scattered: scattered,
        cold: cold
      }
    })
  end

  defp reclaiming(running, last) do
    (3 * @gib)
    |> with_scattered()
    |> snapshot()
    |> Map.put(:reclaim, %{running: running, last: last})
  end

  describe "giving back what the VM doesn't use" do
    test "says what is free and what is cold cache, under what the VM holds here, beside the button" do
      {page, text} = card(monitor: snapshot(with_scattered(3 * @gib)), vm: %{status: :running})

      assert text.("#vm-host #vm-scattered") =~ "Of it: 3.0 GB free in the VM, 2.0 GB cold cache"
      assert text.("#vm-reclaim") =~ "Return it"
      assert LazyHTML.query(page, "#vm-reclaim[disabled]") |> Enum.count() == 0
      assert LazyHTML.query(page, "#vm-reclaimed") |> Enum.count() == 0
      assert text.("#vm-host-help") =~ "whole 2 MiB blocks"
      assert text.("#vm-host-help") =~ "The cache in use stays"

      # A sample that doesn't know the cold cache says only what is free.
      {_page, text} =
        card(monitor: snapshot(with_scattered(3 * @gib, nil)), vm: %{status: :running})

      refute text.("#vm-scattered") =~ "cold cache"
    end

    test "has no button when the VM reports no free memory" do
      {page, _text} = card(monitor: snapshot(with_scattered(nil)), vm: %{status: :running})
      assert LazyHTML.query(page, "#vm-reclaim") |> Enum.count() == 0
      assert LazyHTML.query(page, "#vm-scattered") |> Enum.count() == 0

      # A snapshot from before the button existed reads the same.
      {page, _text} = card(monitor: snapshot(sample()), vm: %{status: :running})
      assert LazyHTML.query(page, "#vm-reclaim") |> Enum.count() == 0
    end

    test "while it runs the button waits; then it says what it gave back, or why it failed" do
      {page, text} = card(monitor: reclaiming(true, nil), vm: %{status: :running})
      assert LazyHTML.query(page, "#vm-reclaim[disabled]") |> Enum.count() == 1
      assert text.("#vm-reclaim") =~ "Returning…"

      done = %{
        at: DateTime.add(@until, -120, :second),
        scattered: 9 * @gib,
        cache: 6 * @gib,
        error: nil
      }

      {page, text} = card(monitor: reclaiming(false, done), vm: %{status: :running})
      assert LazyHTML.query(page, "#vm-reclaim[disabled]") |> Enum.count() == 0

      assert text.("#vm-reclaimed") =~
               "Returned 2 min ago: 6.0 GB of cold cache and 9.0 GB free in pieces"

      assert LazyHTML.query(page, "#vm-host-warning") |> Enum.count() == 0

      failed = %{done | cache: nil, error: "mwt-reclaim: 10: cannot create compact_memory"}
      {page, text} = card(monitor: reclaiming(false, failed), vm: %{status: :running})
      assert text.("#vm-reclaimed") =~ "Returning failed: mwt-reclaim: 10: cannot create"
      assert LazyHTML.query(page, "#vm-host-warning") |> Enum.count() == 1
    end
  end

  test "a sparkline breaks where the VM wasn't running, and ends at the latest sample" do
    marks = Monitor.marks(Monitor.series(history(), :cpu), 100, @until)
    assert length(marks.lines) == 2
    assert length(marks.bands) == length(history())
    # The latest is 0%: at the bottom.
    assert marks.last > 90

    # Points older than ten minutes are left out; nothing to draw is fine.
    old = [{at(700), 50.0}, {at(0), 50.0}]
    assert %{lines: [_], bands: [_]} = Monitor.marks(old, 100, @until)
    assert %{lines: [], bands: [], last: nil} = Monitor.marks([], 100, @until)
  end

  describe "on the sandbox page" do
    setup %{conn: conn}, do: sign_in(conn)

    # What the monitor's script prints in a VM with 1 MiB free in pieces
    # and 2 MiB of cold cache.
    @reading """
    @stat
    cpu  100 0 0 900 0 0 0 0 0 0
    cpu0 100 0 0 900 0 0 0 0 0 0
    @uptime
    100.00 0.00
    @loadavg
    0.10 0.20 0.30 1/50 99
    @meminfo
    MemTotal:        1000000 kB
    MemFree:          500000 kB
    MemAvailable:     800000 kB
    Inactive(file):     2048 kB
    @buddy
    Node 0, zone   Movable    256    0    0    0    0    0    0    0    0    0    8
    @reporting
    9
    @conf
    4096
    100
    @procs
    @end
    """

    @reclaim ["sh", "-c", MWTClient.Sandbox.MemoryControl.reclaim_script(), "mwt-reclaim"]

    # Waits for the monitor's task, sampling or giving memory back, then for
    # the monitor to take its result.
    defp settle(monitor, key) do
      state = :sys.get_state(monitor)

      case Map.fetch!(state, key) do
        %Task{pid: pid} -> wait_for(monitor, pid)
        %{task: %Task{pid: pid}} -> wait_for(monitor, pid)
        nil -> state
      end
    end

    defp wait_for(monitor, pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      :sys.get_state(monitor)
    end

    test "the button gives back what the VM doesn't use, and the tile follows it",
         %{conn: conn, username: username} do
      test = self()

      MWTClient.StandIns.put_guest(username, %{
        exec: fn
          ["sh", "-c", _script, "mwt-monitor", "/proc"] ->
            {:ok, @reading}

          @reclaim ->
            send(test, {:reclaim, self()})

            receive do
              {:answer, answer} -> answer
            after
              5_000 -> {:error, "the test didn't answer"}
            end

          _other ->
            {:error, "not in this test"}
        end
      })

      server = MWTClient.Vault.Store.whereis(MWTClient.Sandbox.Server, username)

      :sys.replace_state(server, fn state ->
        %{
          state
          | vm: %{state.vm | exists?: true, status: :running, started_at: DateTime.utc_now()}
        }
      end)

      monitor = MWTClient.Vault.Store.whereis(MWTClient.Sandbox.Monitor, username)
      send(monitor, :tick)
      settle(monitor, :task)

      {:ok, view, _html} = live(conn, ~p"/tools/sandbox")

      assert has_element?(
               view,
               "#vm-scattered",
               "Of it: 1.0 MB free in the VM, 2.0 MB cold cache"
             )

      view |> element("#vm-reclaim") |> render_click()
      assert_receive {:reclaim, task}
      assert has_element?(view, "#vm-reclaim[disabled]", "Returning…")

      # The guest's cache, in KiB, before and after: 2 MiB freed.
      send(task, {:answer, {:ok, "3072 1024\n"}})
      settle(monitor, :reclaiming)

      refute has_element?(view, "#vm-reclaim[disabled]")

      assert has_element?(
               view,
               "#vm-reclaimed",
               "2.0 MB of cold cache and 1.0 MB free in pieces"
             )
    end
  end
end
