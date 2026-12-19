defmodule MWTClient.Sandbox.MemoryControl do
  @moduledoc """
  Shares memory with the desktop using microsandbox's existing virtio-mem
  controls. The configured RAM is a ceiling. The VM boots with at most
  4 GiB, so the rest can be unplugged, and normally grows towards its ceiling.

  The monitor calls this in its sampling task. Only host pressure asks for
  shrinkage; guest demand takes priority over further shrinking. Targets
  leave working memory and headroom in the guest, change in bounded steps,
  and wait for the guest's total to follow a shrink before asking for more.
  Balancing runs no cache-clearing commands in the guest.

  Hotplug is asynchronous, not emergency balloon deflation. An allocation
  larger than the available headroom can still exhaust the guest before
  another sample. The configured ceiling is not a promise that all of it
  is always available when the host also needs memory.

  Free memory also comes back without a resize: the VM's balloon reports
  free blocks (2 MiB, the kernel's `page_reporting_order`), and the VMM
  drops them here. Free memory in smaller pieces, between pages still in
  use, is never reported and stays held here: after a big build, that can
  be most of what the VM freed. So does the guest's file cache, often a
  second copy of what this machine caches of the VM's disks (msb opens
  them without direct I/O). `reclaim/1` frees the guest's cold cache, then
  packs its pages together, so both come back as whole blocks. It runs
  only when you ask, from the monitor (`MWTClient.Sandbox.Monitor.reclaim/1`).
  """

  require Logger

  alias MWTClient.Sandbox.{Bubble, Msb}
  alias MWTClient.Sandbox.Msb.Commands

  @mib 1024 * 1024
  @gib 1024 * @mib
  @step 2 * @gib
  @alignment 128 * @mib

  @doc "The boot allocation, in GiB; it is the lower bound for live shrinking."
  def minimum(maximum_gib), do: min(4, maximum_gib)

  @doc "Reset the boot geometry before every start: live targets also persist in msb."
  def prepare(username, name, maximum_gib) do
    Msb.run(username, Commands.boot_memory(name, minimum(maximum_gib), maximum_gib))
  end

  @doc "Read host memory. Missing or malformed readings never mean zero available RAM."
  def host(root \\ "/proc") do
    with {:ok, text} <- File.read(Path.join(root, "meminfo")),
         [_, total] <- Regex.run(~r/^MemTotal:\s+(\d+) kB$/m, text),
         [_, available] <- Regex.run(~r/^MemAvailable:\s+(\d+) kB$/m, text),
         total = String.to_integer(total) * 1024,
         available = String.to_integer(available) * 1024,
         true <- total > 0 and available <= total do
      %{total: total, available: available}
    else
      _ -> nil
    end
  end

  @doc "The next target in MiB, from guest memory, host memory, and the relay's limits."
  def target(guest, host, limits)

  def target(%{total: total, available: available}, %{total: host_total, available: host_free}, %{
        minimum_mib: low,
        maximum_mib: high,
        target_mib: now
      })
      when total > 0 and available >= 0 and available <= total and
             host_total > 0 and host_free >= 0 and host_free <= host_total and
             low > 0 and high >= low and now >= low and now <= high do
    current = now * @mib
    ceiling = high * @mib
    floor = low * @mib
    reserve = div(host_total, 5) |> max(2 * @gib) |> min(8 * @gib)
    headroom = div(ceiling, 4) |> max(256 * @mib) |> min(4 * @gib)
    working = total - available
    safe = align(working + headroom)
    # MemTotal excludes kernel reservations; allow that difference, but not
    # another whole resize. A slow/refused unplug must not stack requests.
    converged? = total <= current + max(div(current, 20), 128 * @mib)

    bytes =
      cond do
        available < div(headroom, 2) ->
          # Grow even during host pressure when it can spare something.
          spare = max(host_free - min(@gib, div(host_total, 20)), 0)
          current + min(max(@step, safe - current), spare)

        host_free < reserve and converged? ->
          max(current - min(@step, reserve - host_free), safe) |> min(current)

        host_free > reserve + @step ->
          current + min(@step, host_free - reserve)

        true ->
          current
      end

    bytes |> max(floor) |> min(ceiling) |> div(@alignment) |> Kernel.*(div(@alignment, @mib))
  end

  def target(_guest, _host, %{target_mib: now}), do: now

  defp align(bytes), do: div(bytes + @alignment - 1, @alignment) * @alignment

  @doc """
  Balance one running VM, returning its limits and target, any control
  failure, and this machine's available RAM (`host_available`, bytes) for
  the monitor.
  """
  def balance(username, guest, root \\ "/proc") do
    with {:ok, limits} <- Bubble.memory(username) do
      case host(root) do
        nil ->
          Map.put(
            limits,
            :error,
            "Reading this machine's available RAM failed; its memory target is unchanged."
          )

        host ->
          username |> resize(guest, host, limits) |> Map.put(:host_available, host.available)
      end
    else
      {:error, reason} -> %{error: reason}
    end
  end

  defp resize(username, guest, host, limits) do
    next = target(guest, host, limits)

    if next == limits.target_mib do
      Map.put(limits, :error, nil)
    else
      case Bubble.resize_memory(username, next) do
        {:ok, _output} ->
          Logger.info(
            "VM memory target #{limits.target_mib} → #{next} MiB (the VM has #{mib(guest[:available])} MiB free, this machine #{mib(host[:available])})",
            user: username,
            system: :sandbox
          )

          %{limits | target_mib: next} |> Map.put(:error, nil)

        {:error, reason} ->
          MWTClient.LogFile.now_and_then(
            {__MODULE__, username},
            :warning,
            "VM memory target #{limits.target_mib} → #{next} MiB failed: #{MWTClient.LogFile.Redact.scrub(to_string(reason))}",
            user: username,
            system: :sandbox
          )

          Map.put(limits, :error, reason)
      end
    end
  end

  # `$1` is the folder /proc is in and `$2` the one /sys is in, so tests can
  # use their own. The cache is buffers, the page cache and reclaimable
  # slab, as the monitor counts it; the shared memory in the page cache is
  # freed by neither step, so it cancels out of the difference.
  # memory.reclaim frees what it can and says so (EAGAIN) when that is less
  # than asked: packing runs anyway. The last line is the cache before and
  # after, in KiB.
  @reclaim ~S"""
  p=${1:-/proc}
  s=${2:-/sys}
  cache() {
    awk '$1 == "Buffers:" || $1 == "Cached:" || $1 == "SReclaimable:" { kb += $2 }
      END { print kb + 0 }' "$p/meminfo"
  }
  before=$(cache)
  cold=$(awk '$1 == "Inactive(file):" { print $2 + 0 }' "$p/meminfo")
  [ "${cold:-0}" -gt 0 ] && { echo "${cold}K" > "$s/fs/cgroup/memory.reclaim"; } 2>/dev/null
  echo 1 > "$p/sys/vm/compact_memory" || exit 1
  echo "$before $(cache)"
  """

  @doc "The script `reclaim/1` runs in the guest, for `sh -c`."
  @spec reclaim_script() :: String.t()
  def reclaim_script, do: @reclaim

  @doc """
  Gives this machine back what the guest holds and doesn't use. First the
  guest's kernel frees its cold file cache: as much as its inactive list
  holds, least recently used first, as memory pressure would
  (`memory.reclaim` of its root cgroup; the guest has no swap, so only
  cache goes). The cache in use stays. Then it packs the guest's pages
  (`/proc/sys/vm/compact_memory`), so free pieces become whole blocks the VM
  reports free, which this machine takes back within seconds.

  The VM keeps its size. Files whose cache was freed are read again when
  needed, mostly from this machine's own cache; programs may pause briefly
  while their pages move. Returns how much cache was freed, in bytes, when
  the guest's kernel is done: seconds for gigabytes.
  """
  @spec reclaim(%{exec: ([String.t()] -> term())}) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def reclaim(guest) do
    case guest.exec.(["sh", "-c", @reclaim, "mwt-reclaim"]) do
      {:ok, output} -> freed(output)
      {:error, reason, _status} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp freed(output) do
    with [line | _] <- output |> String.split("\n", trim: true) |> Enum.reverse(),
         [before, now] <- String.split(line),
         {before, ""} <- Integer.parse(before),
         {now, ""} <- Integer.parse(now) do
      {:ok, max(before - now, 0) * 1024}
    else
      _ ->
        {:error,
         "The VM's answer came back in a shape MWT can't read: " <> String.slice(output, 0, 200)}
    end
  end

  defp mib(bytes) when is_integer(bytes), do: div(bytes, @mib)
  defp mib(_unknown), do: "?"
end
