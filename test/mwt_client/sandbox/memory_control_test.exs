defmodule MWTClient.Sandbox.MemoryControlTest do
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox.{MemoryControl, Msb}

  @gib 1024 * 1024 * 1024
  @mib 1024 * 1024
  @limits %{minimum_mib: 4096, maximum_mib: 24 * 1024, target_mib: 24 * 1024}

  defp host(free), do: %{total: 32 * @gib, available: trunc(free * @gib)}
  defp guest(total, free), do: %{total: trunc(total * @gib), available: trunc(free * @gib)}

  test "host pressure reclaims cache while preserving working memory and headroom" do
    # 2 GiB working, 16 GiB potentially reclaimable; never wipe all cache.
    next = MemoryControl.target(guest(24, 22), host(1), @limits)
    assert next == 22 * 1024

    limits = %{@limits | target_mib: 6 * 1024}
    assert MemoryControl.target(guest(6, 4), host(1), limits) == 6 * 1024
  end

  test "grows under guest demand, even when the host is below its usual reserve" do
    limits = %{@limits | target_mib: 8 * 1024}
    assert MemoryControl.target(guest(8, 1), host(4), limits) > 8 * 1024
    assert MemoryControl.target(guest(8, 1), host(0.5), limits) == 8 * 1024
  end

  test "host recovery restores capacity without crossing the ceiling" do
    limits = %{@limits | target_mib: 8 * 1024}
    assert MemoryControl.target(guest(8, 6), host(10), limits) == 10 * 1024
    assert MemoryControl.target(guest(24, 22), host(10), @limits) == 24 * 1024
  end

  test "the recovery threshold leaves a dead band" do
    limits = %{@limits | target_mib: 8 * 1024}
    assert MemoryControl.target(guest(8, 6), host(7), limits) == 8 * 1024
    # Returning one full step must not immediately ask for it back.
    assert MemoryControl.target(guest(8, 6), host(8), limits) == 8 * 1024
  end

  test "pending unplug does not stack more shrink requests, and demand can cancel it" do
    limits = %{@limits | target_mib: 16 * 1024}
    assert MemoryControl.target(guest(24, 20), host(1), limits) == 16 * 1024
    assert MemoryControl.target(guest(24, 1), host(4), limits) > 16 * 1024
  end

  test "busy guest isn't shrunk below its working set even under host pressure" do
    assert MemoryControl.target(guest(24, 3), host(1), @limits) == 24 * 1024
  end

  test "invalid or missing readings do not change the target" do
    for input <- [nil, %{}, host(-1), %{total: @gib, available: 2 * @gib}] do
      assert MemoryControl.target(guest(24, 20), input, @limits) == @limits.target_mib
    end

    assert MemoryControl.target(guest(24, 25), host(1), @limits) == @limits.target_mib
  end

  test "small ceilings remain usable and all targets stay within their limits" do
    for maximum <- [1, 2, 4, 8, 24, 512],
        current <- MemoryControl.minimum(maximum)..maximum,
        free <- [0, div(current, 2), current],
        host_free <- [0, 1, 4, 16] do
      limits = %{
        minimum_mib: MemoryControl.minimum(maximum) * 1024,
        maximum_mib: maximum * 1024,
        target_mib: current * 1024
      }

      target = MemoryControl.target(guest(current, free), host(host_free), limits)
      assert target >= limits.minimum_mib and target <= limits.maximum_mib
      assert rem(target * @mib, 128 * @mib) == 0
    end
  end

  @tag :tmp_dir
  test "reads host MemAvailable, without falling back to MemFree", %{tmp_dir: root} do
    File.write!(
      Path.join(root, "meminfo"),
      "MemTotal: 32000000 kB\nMemFree: 1 kB\nMemAvailable: 8000000 kB\n"
    )

    assert MemoryControl.host(root) == %{total: 32_000_000 * 1024, available: 8_000_000 * 1024}
    File.write!(Path.join(root, "meminfo"), "MemTotal: 32000000 kB\nMemFree: 1 kB\n")
    assert MemoryControl.host(root) == nil
  end

  test "create separates boot RAM from the hotplug ceiling" do
    args =
      Msb.Commands.create(%{
        name: "vm",
        image: "alpine",
        cpus: 2,
        memory_gib: 24,
        disk_gib: 4,
        write_budget_gib: 1,
        shell: "/bin/sh",
        shares: [],
        env: []
      })

    assert Enum.chunk_every(args, 2, 1, :discard) |> Enum.member?(["--memory", "4G"])
    assert Enum.chunk_every(args, 2, 1, :discard) |> Enum.member?(["--max-memory", "24G"])
  end

  describe "reclaim/1" do
    defp guest(answer) do
      test = self()

      %{
        exec: fn words ->
          send(test, {:exec, words})
          answer
        end
      }
    end

    test "runs its script in the guest and says how much cache it freed" do
      assert MemoryControl.reclaim(guest({:ok, "9000000 2700000\n"})) ==
               {:ok, (9_000_000 - 2_700_000) * 1024}

      assert_received {:exec, ["sh", "-c", script, "mwt-reclaim"]}
      assert script == MemoryControl.reclaim_script()

      # The cache may have grown meanwhile: nothing was freed then.
      assert MemoryControl.reclaim(guest({:ok, "100 200\n"})) == {:ok, 0}
    end

    test "says why it couldn't" do
      # msb says how the command failed, and with what exit status.
      failed = guest({:error, "sh: can't create /proc/sys/vm/compact_memory", 1})

      assert MemoryControl.reclaim(failed) ==
               {:error, "sh: can't create /proc/sys/vm/compact_memory"}

      assert MemoryControl.reclaim(guest({:error, "msb exec took longer than 300 s"})) ==
               {:error, "msb exec took longer than 300 s"}

      assert {:error, "The VM's answer came back in a shape MWT can't read: " <> _} =
               MemoryControl.reclaim(guest({:ok, "busy\n"}))
    end
  end

  describe "the reclaim script" do
    @describetag :tmp_dir

    # A /proc and a /sys whose kernel files are plain files, to read what
    # the script wrote in them.
    defp kernel(root, inactive_kib) do
      proc = Path.join(root, "proc")
      sys = Path.join(root, "sys")
      File.mkdir_p!(Path.join(proc, "sys/vm"))
      File.mkdir_p!(Path.join(sys, "fs/cgroup"))

      File.write!(Path.join(proc, "meminfo"), """
      MemTotal:       25004708 kB
      MemFree:         9887932 kB
      Buffers:         1007876 kB
      Cached:          7863704 kB
      Active(file):    2565940 kB
      Inactive(file):  #{inactive_kib} kB
      Shmem:              1312 kB
      SReclaimable:    1243012 kB
      """)

      File.write!(Path.join(proc, "sys/vm/compact_memory"), "")
      File.write!(Path.join(sys, "fs/cgroup/memory.reclaim"), "")
      {proc, sys}
    end

    defp run(proc, sys) do
      System.cmd("sh", ["-c", MemoryControl.reclaim_script(), "mwt-reclaim", proc, sys],
        stderr_to_stdout: true
      )
    end

    test "frees as much cache as the inactive list holds, then packs", %{tmp_dir: root} do
      {proc, sys} = kernel(root, 6_304_388)

      assert {output, 0} = run(proc, sys)
      assert File.read!(Path.join(sys, "fs/cgroup/memory.reclaim")) == "6304388K\n"
      assert File.read!(Path.join(proc, "sys/vm/compact_memory")) == "1\n"

      # Buffers, Cached and SReclaimable, before and after: these files don't change.
      cache = 1_007_876 + 7_863_704 + 1_243_012
      assert output == "#{cache} #{cache}\n"
    end

    test "asks to free no cache when none is cold", %{tmp_dir: root} do
      {proc, sys} = kernel(root, 0)

      assert {_output, 0} = run(proc, sys)
      assert File.read!(Path.join(sys, "fs/cgroup/memory.reclaim")) == ""
      assert File.read!(Path.join(proc, "sys/vm/compact_memory")) == "1\n"
    end

    test "packs even when the cache couldn't all be freed, and fails when packing does",
         %{tmp_dir: root} do
      {proc, sys} = kernel(root, 6_304_388)

      # A write the kernel refuses, as memory.reclaim refuses when it freed
      # less than asked.
      reclaim = Path.join(sys, "fs/cgroup/memory.reclaim")
      File.rm!(reclaim)
      File.mkdir!(reclaim)

      assert {output, 0} = run(proc, sys)
      assert File.read!(Path.join(proc, "sys/vm/compact_memory")) == "1\n"
      # Only the cache before and after: the refusal isn't an error.
      assert output =~ ~r/\A\d+ \d+\n\z/

      compact = Path.join(proc, "sys/vm/compact_memory")
      File.rm!(compact)
      File.mkdir!(compact)
      assert {output, 1} = run(proc, sys)
      assert output =~ "compact_memory"
    end
  end
end
