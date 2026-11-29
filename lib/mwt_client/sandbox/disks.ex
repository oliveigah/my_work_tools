defmodule MWTClient.Sandbox.Disks do
  @moduledoc """
  The VM's own disks: ext4 images in the identity's sandbox folder, which
  survive recreating the VM.

    * `home` - `/root`: agent logins and settings, shell history;
    * `cache` - `/cache`: tool versions installed at runtime, package caches;
    * `work` - `/work`: your projects and everything built in them;
    * `memory` - `/root/.optmem`: the VM's own OptMem
      (`MWTClient.Sandbox.Memory`), 2 GiB, apart from Home so
      emptying Home or going back to a copy of it leaves it as it is;
    * `snapshots` - copies of `home` taken before each recreate, at most
      three, so an older image tag can come back with the Home it had.

  Work lives here, not in shared host folders, for two reasons. Nothing on
  the host runs what the VM writes in them. And they are fast: small-file
  work is 4 to 8 times faster on a disk image than through a shared folder.

  The images are sparse: a 64 GiB disk takes host space only as it fills.
  They are made without root (`mkfs.ext4` on a plain file). The host never
  mounts them, so what is inside can be read only through the VM.

  Two tools of this machine do read them: `e2fsck`, when a disk is
  reclaimed (`reclaim!/1`) or grown, and `resize2fs`, when it grows. Root in the VM writes the disks byte for byte, so they parse a
  file system the VM made, and e2fsprogs has had memory errors on crafted
  ones (CVE-2019-5188, CVE-2022-1304). So both run in a bubble
  (`check_words/3`): no network, no home, the system's folders read-only,
  nothing of MWT's environment, and that one image, writable, at
  `/disk.img`. There is no fallback: without `bwrap` they don't run.

  Everything here runs in a task while the VM is stopped, never in the
  sandbox process. A disk the VM is using must not be copied or resized.
  """

  require Logger

  alias MWTClient.LogFile.Redact
  alias MWTClient.Sandbox.{Bubble, Snapshot}

  @memory_gib 2
  # Where a disk is, inside the bubble the tools that read it run in.
  @inside "/disk.img"

  @kept 3
  # Home before the memory, which mounts inside it.
  @names [:home, :cache, :work, :memory]

  @type name :: :home | :cache | :work | :memory
  @type paths :: %{
          dir: Path.t(),
          home: Path.t(),
          cache: Path.t(),
          work: Path.t(),
          memory: Path.t(),
          snapshots: Path.t()
        }
  @type sizes :: %{
          home: pos_integer(),
          cache: pos_integer(),
          work: pos_integer(),
          memory: pos_integer()
        }

  @doc "The disks, in the order they are mounted."
  @spec names() :: [name()]
  def names, do: @names

  @doc "The memory disk's size, in GiB: a few million memories."
  @spec memory_gib() :: pos_integer()
  def memory_gib, do: @memory_gib

  @doc "Where each disk mounts in the VM."
  @spec mount_point(name()) :: String.t()
  def mount_point(:home), do: "/root"
  def mount_point(:cache), do: "/cache"
  def mount_point(:work), do: "/work"
  def mount_point(:memory), do: "/root/.optmem"

  @doc "Where the disks of the sandbox in `dir` live."
  @spec paths(Path.t()) :: paths()
  def paths(dir) do
    disks = Path.join(dir, "disks")

    %{
      dir: disks,
      home: Path.join(disks, "home.img"),
      cache: Path.join(disks, "cache.img"),
      work: Path.join(disks, "work.img"),
      memory: Path.join(disks, "memory.img"),
      snapshots: Path.join(dir, "disk-snapshots")
    }
  end

  @doc "The tools this needs and can't find, by name. Empty when all are there."
  @spec missing_tools() :: [String.t()]
  def missing_tools, do: for(tool <- ~w(mkfs.ext4 e2fsck resize2fs), is_nil(tool(tool)), do: tool)

  @doc """
  Makes the disks that don't exist yet, `sizes` GiB each, and grows any that
  is smaller than its size now, or whose growing didn't finish. Never
  shrinks one.
  """
  @spec ensure!(paths(), sizes()) :: :ok
  def ensure!(paths, sizes) do
    File.mkdir_p!(paths.dir)
    File.mkdir_p!(paths.snapshots)

    for name <- @names do
      path = Map.fetch!(paths, name)
      wanted = Map.fetch!(sizes, name) * gib()

      case File.stat(path) do
        {:error, :enoent} ->
          logged("made", path, wanted, fn -> make!(path, wanted) end)

        {:ok, %File.Stat{size: size}} when size < wanted ->
          logged("grown from #{gib_words(size)}", path, wanted, fn -> grow!(path, wanted) end)

        {:ok, %File.Stat{size: size}} ->
          if growing?(path),
            do:
              logged("grown (finishing a growth cut short)", path, size, fn ->
                grow!(path, size)
              end),
            else: :ok
      end
    end

    :ok
  end

  @doc """
  The file that says a disk's growing hasn't finished: there from before
  its file grows until its file system fills it.
  """
  @spec growing_path(Path.t()) :: Path.t()
  def growing_path(path), do: path <> ".growing"

  defp growing?(path), do: File.exists?(growing_path(path))

  @doc "Replaces a disk with an empty one of the same size."
  @spec empty!(Path.t()) :: :ok
  def empty!(path) do
    size =
      case File.stat(path) do
        {:ok, %File.Stat{size: size}} -> size
        {:error, _} -> raise "the disk #{path} doesn't exist"
      end

    File.rm!(path)
    make!(path, size)
  end

  @doc """
  Copies the Home disk into a new snapshot labelled with `tag`. On btrfs and
  XFS the copy shares blocks with the disk until either changes, so it is
  instant; elsewhere only the blocks in use are copied.
  """
  @spec snapshot!(paths(), String.t() | nil, DateTime.t()) :: Snapshot.t()
  def snapshot!(paths, tag, now) do
    id = Calendar.strftime(now, "%Y%m%dT%H%M%S") <> "-" <> unique()
    started = System.monotonic_time(:millisecond)
    copy!(paths.home, snapshot_path(paths, id))
    Logger.info("Home copied as #{id} in #{System.monotonic_time(:millisecond) - started} ms")
    %Snapshot{id: id, tag: tag, taken_at: now}
  end

  @doc "Replaces the Home disk with a copy of `snapshot`, which stays as it was."
  @spec restore!(paths(), Snapshot.t()) :: :ok
  def restore!(paths, %Snapshot{id: id}) do
    source = snapshot_path(paths, id)
    unless File.regular?(source), do: raise("snapshot #{id} is gone")
    copy!(source, paths.home)
  end

  @doc """
  Splits `snapshots` into those kept, the newest `count` (the
  `vm_snapshots` retention rule's, #{@kept} at first), and those to delete.
  """
  @spec keep([Snapshot.t()], pos_integer()) :: {[Snapshot.t()], [Snapshot.t()]}
  def keep(snapshots, count \\ @kept),
    do: snapshots |> Enum.sort_by(& &1.taken_at, {:desc, DateTime}) |> Enum.split(count)

  @doc "Deletes a snapshot's copy."
  @spec delete!(paths(), Snapshot.t()) :: :ok
  def delete!(paths, %Snapshot{id: id}) do
    case File.rm(snapshot_path(paths, id)) do
      :ok ->
        Logger.info("copy of Home #{id} deleted")

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("copy of Home #{id} not deleted: #{:file.format_error(reason)}")
    end

    :ok
  end

  @doc """
  Gives the host back the space a disk holds for what the VM deleted:
  `e2fsck -f -y -E discard` checks the file system and frees in the image
  every block it no longer uses. Only while the VM is stopped. Returns how
  much host space the disk took before and after, in bytes.
  """
  @spec reclaim!(Path.t()) :: %{before: non_neg_integer(), after: non_neg_integer()}
  def reclaim!(path) do
    before = used(path)

    case checked("e2fsck", ["-f", "-y", "-E", "discard"], path) do
      # 0 is clean, 1 is "errors corrected": both leave a sound file system.
      {output, status} when status in [0, 1] ->
        corrected(status, path, output)
        %{before: before, after: used(path)}

      {output, status} ->
        raise "checking #{path} failed (#{status}): #{String.trim(output)}"
    end
  end

  @doc "How much host space a disk takes now, in bytes: what the VM has written, not its size."
  @spec used(Path.t()) :: non_neg_integer()
  def used(path) do
    case MWTClient.Executable.cmd("stat", ["--format=%b %B", path], stderr_to_stdout: true) do
      {output, 0} ->
        [blocks, block_size] = output |> String.split() |> Enum.map(&String.to_integer/1)
        blocks * block_size

      _missing ->
        0
    end
  end

  @doc "Where the copy of Home `id` is."
  @spec snapshot_path(paths(), String.t()) :: Path.t()
  def snapshot_path(paths, id), do: Path.join(paths.snapshots, id <> ".img")

  @doc """
  Whether the copy `snapshot` stands for is there. Copies of Home recorded
  before Home was a disk (2026-11-13) have none.
  """
  @spec snapshot?(paths(), Snapshot.t()) :: boolean()
  def snapshot?(paths, %Snapshot{id: id}), do: File.regular?(snapshot_path(paths, id))

  # A sparse file, then a file system in it, owned by root as the VM sees
  # it, filling it: nothing of an older disk's growing is left to finish.
  defp make!(path, bytes) do
    File.rm(growing_path(path))
    run!("truncate", ["--size=#{bytes}", path])
    run!(tool!("mkfs.ext4"), ["-q", "-F", "-E", "root_owner=0:0", "-L", label(path), path])
    File.chmod!(path, 0o600)
    :ok
  end

  # `resize2fs` wants the file system checked first, and the check comes
  # before the file grows: a check that fails leaves the file as it was,
  # and the next start tries again, failing with why. Then the file, then
  # the file system into the new room. `ensure!/2` tells a disk to grow by
  # its file's size, so between the two, a file bigger than its file
  # system would look grown: `growing_path/1` says otherwise, from before
  # the file grows until `resize2fs` is done, and the next start finishes
  # what a `resize2fs` that failed, or MWT stopping, left, the file as it
  # is (`resize2fs` on a file system that fills it changes nothing).
  defp grow!(path, bytes) do
    case checked("e2fsck", ["-f", "-p"], path) do
      # 0 is clean, 1 is "errors corrected": both leave a sound file system.
      {output, status} when status in [0, 1] -> corrected(status, path, output)
      {output, status} -> raise "checking #{path} failed (#{status}): #{String.trim(output)}"
    end

    File.write!(growing_path(path), "")
    run!("truncate", ["--size=#{bytes}", path])

    case checked("resize2fs", [], path) do
      {_, 0} -> File.rm!(growing_path(path))
      {output, status} -> raise "resize2fs failed (#{status}): #{String.trim(output)}"
    end
  end

  # A disk made or grown, in the log with its size and how long it took.
  defp logged(what, path, bytes, fun) do
    started = System.monotonic_time(:millisecond)
    fun.()

    Logger.info(
      "disk #{Path.basename(path)} #{what}: #{gib_words(bytes)} in #{System.monotonic_time(:millisecond) - started} ms"
    )
  end

  defp gib_words(bytes), do: "#{Float.round(bytes / gib(), 1)} GiB"

  # The file system was damaged, and e2fsck repaired it: sound now, but
  # what the VM wrote last may be gone. Worth knowing when something is.
  defp corrected(0, _path, _output), do: :ok

  defp corrected(1, path, output),
    do:
      Logger.warning("e2fsck corrected errors on #{Path.basename(path)}: #{Redact.scrub(output)}")

  # One of e2fsprogs' tools on the image at `path`, in its bubble.
  defp checked(tool, args, path) do
    bwrap =
      Bubble.bwrap() ||
        raise "bwrap isn't installed (package bubblewrap): MWT reads the VM's disks only in a bubble"

    {:ok, %File.Stat{type: :regular}} = File.lstat(path)
    [command | words] = check_words(bwrap, [tool!(tool) | args], path)
    System.cmd(command, words, stderr_to_stdout: true)
  end

  @doc """
  The command line that runs `tool_args`, a tool of e2fsprogs and its
  arguments, on the image at `path` in its bubble, with `bwrap`: the image
  is the last argument, at #{@inside}.

      iex> words = MWTClient.Sandbox.Disks.check_words("bwrap", ["/usr/sbin/e2fsck", "-f"], "/d/home.img")
      iex> Enum.take(words, 2)
      ["bwrap", "--unshare-all"]
      iex> Enum.chunk_every(words, 3, 1) |> Enum.member?(["--bind", "/d/home.img", "/disk.img"])
      true
      iex> Enum.take(words, -3)
      ["/usr/sbin/e2fsck", "-f", "/disk.img"]
  """
  @spec check_words(String.t(), [String.t()], Path.t()) :: [String.t()]
  def check_words(bwrap, tool_args, path) do
    [bwrap, "--unshare-all", "--die-with-parent", "--new-session"] ++
      ["--ro-bind", "/usr", "/usr"] ++
      Bubble.usr_links() ++
      ["--ro-bind", "/etc", "/etc"] ++
      ~w(--proc /proc --dev /dev --tmpfs /tmp) ++
      ["--bind", path, @inside, "--chdir", "/", "--"] ++
      ["/usr/bin/env", "-i", "PATH=/usr/sbin:/usr/bin", "LC_ALL=C"] ++
      tool_args ++ [@inside]
  end

  defp label(path), do: "mwt-" <> Path.basename(path, ".img")

  # A whole-file copy that shares blocks where the file system can, and
  # keeps holes as holes where it can't.
  defp copy!(source, destination) do
    partial = destination <> ".part"
    File.rm(partial)
    run!("cp", ["--reflink=auto", "--sparse=always", source, partial])
    File.chmod!(partial, 0o600)
    File.rename!(partial, destination)
    :ok
  end

  defp run!(command, args) do
    case System.cmd(command, args, stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {output, status} ->
        raise "#{Path.basename(command)} failed (#{status}): #{String.trim(output)}"
    end
  end

  defp tool!(name), do: tool(name) || raise("#{name} isn't installed (package e2fsprogs)")

  # The e2fsprogs tools sit in /usr/sbin, which isn't on every user's PATH.
  defp tool(name) do
    MWTClient.Executable.find(name) ||
      Enum.find(["/usr/sbin/#{name}", "/sbin/#{name}"], &File.regular?/1)
  end

  defp gib, do: 1024 * 1024 * 1024
  defp unique, do: :crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)
end
