defmodule MWTClient.Sandbox.RecorderTest do
  use ExUnit.Case, async: true

  # The VM's recorder (`priv/sandbox/mwt-recorder`), run here with python3
  # as the VM runs it, pointed at a /proc, a /dev/kmsg and a Cache of the
  # test's.

  @booted ~U[2026-12-19 00:40:00Z]
  @boot_id "7a172f78-1e80-4a3c-b391-13710b41b790"
  @boot_folder "2026-12-19T00-40-00Z-7a172f78"

  setup do
    base = Path.join(System.tmp_dir!(), "recorder-#{System.unique_integer([:positive])}")
    on_exit(fn -> MWTClient.TestFolders.remove!(base) end)
    proc = Path.join(base, "proc")

    write(proc, "stat", "cpu  1 2 3 4\nbtime #{DateTime.to_unix(@booted)}\n")
    write(proc, "uptime", "600.25 1200.00\n")
    write(proc, "loadavg", "4.59 4.44 4.03 3/120 999\n")
    write(proc, "sys/kernel/random/boot_id", @boot_id <> "\n")
    write(proc, "sys/kernel/osrelease", "6.12.118\n")

    write(proc, "meminfo", """
    MemTotal:       14125732 kB
    MemFree:         3788800 kB
    MemAvailable:    5508460 kB
    Cached:          2048000 kB
    Shmem:              3392 kB
    Slab:            1343764 kB
    SUnreclaim:       116600 kB
    AnonPages:       7514352 kB
    PageTables:        40808 kB
    Committed_AS:   10806044 kB
    """)

    write(proc, "zoneinfo", """
    Node 0, zone    DMA32
      pages free     415232
            min      9216
            managed  830208
    Node 0, zone   Normal
      pages free     58624
            managed  177664
    Node 0, zone  Movable
      pages free     439296
            managed  2523136
    Node 0, zone   Device
      pages free     0
            managed  0
    """)

    page = 4096
    process(proc, 42, "java", ["java", "-Xmx4g", "-jar", "gradle.jar"], div(2 * 1024 ** 3, page))
    process(proc, 7, "claude", ["claude", "--verbose"], div(200 * 1024 ** 2, page))
    # A kernel thread: no memory of its own, left out.
    process(proc, 2, "kthreadd", [], 0)

    kmsg = Path.join(base, "kmsg")

    File.write!(kmsg, """
    6,1,0,-;Linux version 6.12.118
    4,2,100500000,-;java invoked oom-killer: gfp_mask=0xcc0(GFP_KERNEL), order=0
     SUBSYSTEM=memory
    3,3,100600000,-;Out of memory: Killed process 42 (java) total-vm:9000000kB
    """)

    vm = Path.join(base, "mwt-vm")
    File.write!(vm, "id=1983a7c9\ncreated=2026-12-08T15:05:52Z\nimage=img:1\nname=mwt-test\n")

    boots = Path.join(base, "cache/mwt/boots")

    record = fn extra ->
      System.cmd(
        "python3",
        ["-I", Path.join([:code.priv_dir(:mwt_client), "sandbox", "mwt-recorder"])],
        env:
          [
            {"MWT_RECORDER_DIR", boots},
            {"MWT_RECORDER_PROC", proc},
            {"MWT_RECORDER_KMSG", kmsg},
            {"MWT_RECORDER_LOCK", Path.join(base, "recorder.lock")},
            {"MWT_VM_FILE", vm},
            {"MWT_RECORDER_INTERVAL", "0"},
            {"MWT_RECORDER_SAMPLES", "2"}
          ] ++ extra,
        stderr_to_stdout: true
      )
    end

    %{base: base, boots: boots, kmsg: kmsg, record: record}
  end

  defp write(root, path, text) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp process(proc, pid, comm, argv, pages) do
    write(proc, "#{pid}/statm", "#{pages * 3} #{pages} 0 0 0 0 0\n")
    write(proc, "#{pid}/comm", comm <> "\n")
    write(proc, "#{pid}/cmdline", Enum.map_join(argv, &(&1 <> <<0>>)))
  end

  test "keeps a boot's kernel messages, its memory and its busiest processes, in a folder of its own",
       %{boots: boots, record: record} do
    assert {"", 0} = record.([])
    folder = Path.join(boots, @boot_folder)

    boot = File.read!(Path.join(folder, "boot.txt"))
    assert boot =~ "boot_id=#{@boot_id}\n"
    assert boot =~ "booted=2026-12-19T00:40:00Z\n"
    assert boot =~ "vm_name=mwt-test\n"

    # Each message at the time it was logged, its key=value lines left out.
    kernel = File.read!(Path.join(folder, "kernel.log"))
    assert kernel =~ "2026-12-19T00:40:00.000Z [    0.000000] info: Linux version 6.12.118\n"

    assert kernel =~
             "2026-12-19T00:41:40.600Z [  100.600000] err: Out of memory: Killed process 42 (java)"

    refute kernel =~ "SUBSYSTEM"

    samples = File.read!(Path.join(folder, "samples.log"))

    assert length(Regex.scan(~r/^@ .* up 600 s, load 4.59 4.44 4.03, 2 processes$/m, samples)) ==
             2

    assert samples =~ "memory MiB: total 13794 available 5379 free 3700 anon 7338"
    assert samples =~ "slab 1312 (unreclaimable 113)"
    # The kernel's own allocations fit only in the zones the VM booted with.
    assert samples =~ "zones MiB free/size: DMA32 1622/3243 Normal 229/694 Movable 1716/9856\n"
    assert [java, claude] = Regex.scan(~r/^ +\d+ MiB .*$/m, samples) |> Enum.take(2)
    assert hd(java) =~ ~r/^ +2048 MiB  42 +java: java -Xmx4g -jar gradle.jar$/
    assert hd(claude) =~ ~r/^ +200 MiB  7 +claude: claude --verbose$/
    refute samples =~ "kthreadd"
  end

  test "started again in the same boot, it goes on from the last message it kept",
       %{boots: boots, kmsg: kmsg, record: record} do
    assert {"", 0} = record.([])
    File.write!(kmsg, "4,4,200000000,-;a hung task\n", [:append])
    assert {"", 0} = record.([])

    folder = Path.join(boots, @boot_folder)
    kernel = File.read!(Path.join(folder, "kernel.log"))
    assert length(Regex.scan(~r/Out of memory/, kernel)) == 1
    assert length(Regex.scan(~r/a hung task/, kernel)) == 1

    assert length(Regex.scan(~r/^recorder_started=/m, File.read!(Path.join(folder, "boot.txt")))) ==
             2

    assert length(Regex.scan(~r/^@ /m, File.read!(Path.join(folder, "samples.log")))) == 4
  end

  test "keeps the newest ten boots, and moves a file past its size aside",
       %{boots: boots, record: record} do
    older =
      for day <- 1..11 do
        name = "2026-11-#{String.pad_leading("#{day}", 2, "0")}T08-00-00Z-0000000#{rem(day, 10)}"
        File.mkdir_p!(Path.join(boots, name))
        name
      end

    File.mkdir_p!(Path.join(boots, "notes"))

    assert {"", 0} = record.([{"MWT_RECORDER_MAX_BYTES", "1500"}, {"MWT_RECORDER_SAMPLES", "4"}])

    kept = boots |> File.ls!() |> Enum.sort()
    assert kept == Enum.sort(["notes", @boot_folder | Enum.drop(older, 2)])

    folder = Path.join(boots, @boot_folder)
    assert File.exists?(Path.join(folder, "samples.1.log"))
    assert File.stat!(Path.join(folder, "samples.log")).size <= 1500
  end

  test "doesn't start while another one runs", %{base: base, boots: boots} do
    lock = Path.join(base, "recorder.lock")
    File.touch!(lock)

    {output, status} =
      System.cmd(
        "flock",
        [
          lock,
          "python3",
          "-I",
          Path.join([:code.priv_dir(:mwt_client), "sandbox", "mwt-recorder"])
        ],
        env: [{"MWT_RECORDER_DIR", boots}, {"MWT_RECORDER_LOCK", lock}],
        stderr_to_stdout: true
      )

    assert {output, status} == {"", 0}
    refute File.exists?(boots)
  end
end
