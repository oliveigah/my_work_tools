defmodule MWTClient.Sandbox.Memory do
  @moduledoc """
  The VM's own OptMem, at `/root/.optmem` on a disk of its own
  (`MWTClient.Sandbox.Disks`), and MWT's copy of it on this machine, in the
  workspace's `optmem/` (`MWTClient.Sandbox.Workspace.memory/1`). MWT
  reaches the VM's through the running VM only, with `msb exec` (the guest
  map, `MWTClient.Sandbox.Guest`). Agents in the VM aren't told of the copy:
  keeping it is MWT's work, none of theirs. Yours, `~/.optmem`, is none of
  either: MWT reads it only when you ask for a VM to start from it.

    * The `memo` tool and an empty memory are put there by the VM itself,
      after each boot (`priv/sandbox/mwt-boot`), from `/mnt/mwt/bin/memo`,
      while the OptMem feature is on (`MWTClient.Sandbox.Settings`). The
      tool is MWT's own copy of OptMem (`vm_memo/0`): one file, vendored
      at the commit `scripts/optmem.pin` names (`pin/0`), never what this
      machine has.
    * `copy_out/4` - the VM's `~/.optmem` as it is, copied here: OptMem's
      own files (`LOG.txt`, `config`, `TREE/<size>`) of its memory and of
      the memories it set aside (`memory.before-…`), plain files, nothing
      else the VM holds (`copied_path?/1`). Only the files that changed
      since the last copy come, each read under memo's lock in the VM, so
      none is caught half written. Nothing here is ever lost: a file the VM
      removed stays, one that grew takes its new bytes, and one the VM
      changed any other way (a log rewritten, a summary forgotten) is
      replaced, the version it replaces moved to `optmem.before-STAMP/`
      beside the copy. So the copy is held, whole, to what an import takes
      (`check_limits/1`). Run every minute while the VM runs, and before it
      stops or is made again, while OptMem is on
      (`MWTClient.Sandbox.Server.MemoryCopy`).
    * `restore/2` - at boot, a VM whose memory is empty or missing (a new
      memory disk, a new machine after an import) takes the copy, while
      OptMem is on (`at_boot/4`).
    * `seed/2` - when you ask at creation, a copy of your memory
      (`LOG.txt`, `TREE/`, `config`) replaces the VM's, which is moved
      aside there, never deleted.
    * `start_empty/2` - when you ask at creation, the VM's memory starts
      empty: it is moved aside there, and the copy here, so neither comes
      back at boot.
    * `read_copy/1`, `take_in/3` - the copy as an export holds it, and an
      import's into it (`MWTClient.Sandbox.MemoryTransfer`).
    * `move_in/2` - a VM made before 2026-11-16 kept its memory in a folder
      of this machine; the first start of one with the disk copies it in.

  The copy is plain files, readable by your tools, read-only (0444), so
  nothing here writes into it by mistake, in folders only you can open
  (0700): `MEMORY_DIR=~/mwt-vm/optmem/memory memo recall …` reads it as it
  is. MWT never runs anything from the VM's memory.
  """

  alias MWTClient.Files
  alias MWTClient.Sandbox.{FolderSync, Scratch, Secrets, Workspace}

  @vm "/root/.optmem"
  @shared ["LOG.txt", "TREE", "config"]
  # memo's LOG_REC: each memory is one record of this many bytes.
  @record 320
  @log "memory/LOG.txt"
  # What a copy takes: at most this many files, and bytes, the memory disk's
  # size; and what one read from the VM brings, at most.
  @max_files 20_000
  @max_bytes 2 * 1024 * 1024 * 1024
  @max_list 16 * 1024 * 1024
  @batch_bytes 64 * 1024 * 1024
  @batch_files 500
  # Room for files that grew between the list and the read.
  @grown 16 * 1024 * 1024
  # How many copies set aside MWT makes before it stops and asks you: a VM
  # that rewrote its memory over and over would fill this machine.
  @max_set_aside 10
  # OptMem's layout, the only files the copy takes: its memory, or one set
  # aside (`memory.before-20261129T230223`, `memory.before-dedup-…`), and in
  # it a summary level per size.
  @folder ~r/\Amemory(\.before-[A-Za-z0-9][A-Za-z0-9_-]{0,99})?\z/
  @tree ~r/\A[1-9][0-9]{0,18}\z/

  # Run in the VM by python3: every plain file of its ~/.optmem, at most
  # three folders deep, as size, modification time and path, each ended by
  # a NUL. memo and its lock files are MWT's and memo's, not memories.
  @list ~S"""
  import os, stat, sys
  root = sys.argv[1]
  out = sys.stdout.buffer
  skip = {"memo", "lost+found", "memory.incoming", "memory.restore"}
  if os.path.isdir(root):
      for top, dirs, files in os.walk(root):
          rel = os.path.relpath(top, root)
          depth = 0 if rel == "." else rel.count(os.sep) + 1
          dirs[:] = sorted(d for d in dirs
                           if depth < 2 and not d.startswith(".")
                           and not (depth == 0 and d in skip))
          for name in sorted(files):
              if name.startswith(".") or (depth == 0 and name in skip):
                  continue
              st = os.lstat(os.path.join(top, name))
              if not stat.S_ISREG(st.st_mode):
                  continue
              path = name if depth == 0 else os.path.join(rel, name)
              out.write(b"%d\0%d\0" % (st.st_size, st.st_mtime_ns) + os.fsencode(path) + b"\0")
  """

  # Run in the VM by python3: the files named, under memo's lock, each as
  # its path, its size and its bytes; `-` for one that is gone or isn't a
  # plain file any more.
  @read ~S"""
  import fcntl, os, stat, sys
  root, paths = sys.argv[1], sys.argv[2:]
  out = sys.stdout.buffer
  lock = None
  if os.path.isdir(os.path.join(root, "memory")):
      lock = open(os.path.join(root, "memory", ".lock"), "a")
      fcntl.flock(lock, fcntl.LOCK_EX)
  for path in paths:
      data = None
      try:
          fd = os.open(os.path.join(root, path), os.O_RDONLY | os.O_NOFOLLOW)
          with os.fdopen(fd, "rb") as f:
              if stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                  data = f.read()
      except OSError:
          pass
      out.write(os.fsencode(path) + b"\0")
      out.write(b"-\0" if data is None else b"%d\0" % len(data) + data)
  """

  # Run in the VM by python3: under memo's own lock, the memory staged in
  # `incoming` takes the place of the VM's, part by part, in the same
  # folder, so the lock file stays where memo looks for it. `aside`: the
  # VM's is moved to memory.before-STAMP (a copy of yours going in, or
  # nothing, when it starts empty); else
  # it must hold no memory (the copy going back), and its empty parts go.
  # Folders the VM set aside come with a copy going back, unless it has
  # them.
  @swap ~S"""
  import fcntl, os, shutil, sys
  root, incoming, stamp, mode = sys.argv[1:5]

  # The copy here is read-only; memo writes the VM's.
  def writable(path):
      if os.path.isfile(path):
          os.chmod(path, 0o644)
      for top, dirs, files in os.walk(path):
          os.chmod(top, 0o755)
          for name in files:
              os.chmod(os.path.join(top, name), 0o644)

  memory = os.path.join(root, "memory")
  names = ["LOG.txt", "TREE", "config"]
  os.makedirs(memory, exist_ok=True)
  source = os.path.join(incoming, "memory") if mode == "restore" else incoming
  try:
      with open(os.path.join(memory, ".lock"), "a") as lock:
          fcntl.flock(lock, fcntl.LOCK_EX)
          log = os.path.join(memory, "LOG.txt")
          if mode == "restore":
              if os.path.isfile(log) and os.path.getsize(log) > 0:
                  print("mwt: the VM has a memory")
                  sys.exit(3)
              for name in names:
                  path = os.path.join(memory, name)
                  if os.path.isdir(path) and not os.path.islink(path):
                      shutil.rmtree(path)
                  elif os.path.lexists(path):
                      os.remove(path)
          elif any(os.path.lexists(os.path.join(memory, n)) for n in names):
              before = base = os.path.join(root, "memory.before-" + stamp)
              n = 2
              while os.path.lexists(before):
                  before, n = base + "-" + str(n), n + 1
              os.makedirs(before)
              for name in names:
                  if os.path.lexists(os.path.join(memory, name)):
                      os.rename(os.path.join(memory, name), os.path.join(before, name))
          for name in names:
              if os.path.lexists(os.path.join(source, name)):
                  os.rename(os.path.join(source, name), os.path.join(memory, name))
                  writable(os.path.join(memory, name))
          if mode == "restore":
              for name in sorted(os.listdir(incoming)):
                  if name.startswith("memory.before-") and not os.path.lexists(os.path.join(root, name)):
                      os.rename(os.path.join(incoming, name), os.path.join(root, name))
                      writable(os.path.join(root, name))
  finally:
      shutil.rmtree(incoming, ignore_errors=True)
  """
  @has_memory "mwt: the VM has a memory"

  @typedoc "What the pages show of the last copy out."
  @type status :: %{
          files: non_neg_integer(),
          memories: non_neg_integer() | nil,
          copied_at: DateTime.t(),
          changed_at: DateTime.t() | nil,
          error: String.t() | nil,
          set_aside: Path.t() | nil,
          skipped: non_neg_integer()
        }

  @typedoc """
  What MWT knows of its copy: the VM's files as they were when last
  brought, by path, as size and modification time, so only those that
  changed are read again; and the last copy's status. Nil before the first.
  """
  @type known :: %{
          brought: %{String.t() => {non_neg_integer(), non_neg_integer()}},
          status: status()
        }

  @doc "Where the VM keeps its memory."
  @spec vm_path() :: Path.t()
  def vm_path, do: @vm

  @pin_file Path.expand("../../../scripts/optmem.pin", __DIR__)
  @external_resource @pin_file
  @pin (for line <- File.read!(@pin_file) |> String.split("\n"),
            line =~ ~r/^[A-Z0-9_]+=/,
            into: %{} do
          [key, value] = String.split(line, "=", parts: 2)
          {key, value}
        end)

  @doc """
  The OptMem MWT ships: `REPOSITORY`, `REVISION` and `MEMO_SHA256`, from
  `scripts/optmem.pin` (`mix optmem.update REVISION` moves it).
  """
  @spec pin() :: %{String.t() => String.t()}
  def pin, do: @pin

  @doc "The `memo` tool the VM gets: MWT's vendored copy of OptMem, at `pin/0`'s commit."
  @spec vm_memo() :: Path.t()
  def vm_memo, do: Path.join([:code.priv_dir(:mwt_client), "optmem", "memo"])

  @doc "Your `memo` tool, or nil when OptMem isn't installed here."
  @spec host_memo() :: Path.t() | nil
  def host_memo do
    path = Path.join(System.user_home!(), ".optmem/memo")
    if File.regular?(path, [:raw]), do: path
  end

  @doc "Your memory's folder."
  @spec host_memory() :: Path.t()
  def host_memory,
    do: System.get_env("MEMORY_DIR") || Path.join(System.user_home!(), ".optmem/memory")

  @doc "Whether you have a memory a VM can start from."
  @spec host_memory?() :: boolean()
  def host_memory?, do: host_memo() != nil and File.regular?(Path.join(host_memory(), "LOG.txt"))

  @doc """
  Whether `path`, relative to the VM's `~/.optmem`, is one the copy takes:
  a file of OptMem's own, `LOG.txt`, `config` or `TREE/<size>`, in its
  memory or in one it set aside (`memory.before-…`). Nothing else the VM
  holds is written on this machine.

      iex> MWTClient.Sandbox.Memory.copied_path?("memory.before-20261129T222112/TREE/16")
      true
      iex> MWTClient.Sandbox.Memory.copied_path?("memory.before-dedup-20261129T222112/LOG.txt")
      true
      iex> MWTClient.Sandbox.Memory.copied_path?("memory/../../.bashrc")
      false
      iex> MWTClient.Sandbox.Memory.copied_path?("docs/run.desktop")
      false
  """
  @spec copied_path?(String.t()) :: boolean()
  def copied_path?(path) when is_binary(path) do
    case String.split(path, "/") do
      [folder, name] when name in ["LOG.txt", "config"] -> memory_folder?(folder)
      [folder, "TREE", size] -> memory_folder?(folder) and Regex.match?(@tree, size)
      _other -> false
    end
  end

  def copied_path?(_other), do: false

  defp memory_folder?(name), do: Regex.match?(@folder, name)

  @doc """
  `:ok` when a copy whose files have these sizes, by path, is one an import
  takes: at most 20,000 files and 2 GiB, what the VM's memory disk holds.
  Else what it holds past that. MWT's copy never grows past it, so an
  export always imports.
  """
  @spec check_limits(%{String.t() => non_neg_integer()}) :: :ok | {:error, String.t()}
  def check_limits(sizes), do: check_limits(map_size(sizes), sizes |> Map.values() |> Enum.sum())

  defp check_limits(files, _bytes) when files > @max_files,
    do: {:error, "more than #{@max_files} files"}

  defp check_limits(_files, bytes) when bytes > @max_bytes, do: {:error, "more than 2 GiB"}
  defp check_limits(_files, _bytes), do: :ok

  @doc "How many memories a log of `bytes` holds."
  @spec memories(non_neg_integer()) :: non_neg_integer()
  def memories(bytes), do: div(bytes, @record)

  # ---------------------------------------------------------------- copy out

  @doc """
  Copies the VM's memory, behind `guest`, into the workspace at `root`:
  only what changed since `known` (nil: everything is compared), and never
  a file holding one of `secrets`, a grant's real value, which nothing in
  the VM should have. Returns what MWT knows after it, its status saying
  what went wrong, if anything, and the value found, if one was:
  `{:value, grant, path}`, for the firewall.

  The copy keeps what the VM removed, so it is held to what an import
  takes, whole (`check_limits/1`): a copy that would pass it brings
  nothing, and says why.

  Copies for the same workspace run one at a time.
  """
  @spec copy_out(map(), Path.t(), known() | nil, Secrets.t() | nil) ::
          {known(), nil | {:value, String.t(), String.t()}}
  def copy_out(guest, root, known, secrets \\ nil) do
    with_copy(root, fn ->
      case list(guest) do
        {:ok, listed, skipped} ->
          files = map_size(listed)
          bytes = listed |> Map.values() |> Enum.sum_by(&elem(&1, 0))

          cond do
            files > @max_files ->
              {failed(known, "The VM's memory holds more than #{@max_files} files"), nil}

            bytes > @max_bytes ->
              {failed(known, "The VM's memory holds more than 2 GiB"), nil}

            true ->
              copy_listed(guest, root, known, {listed, skipped}, secrets)
          end

        {:error, message} ->
          {failed(known, message), nil}
      end
    end)
  end

  # The files listed that changed, into the copy, unless with them it would
  # pass what an import takes: then nothing more comes.
  defp copy_listed(guest, root, known, {listed, skipped}, secrets) do
    brought = (known && known.brought) || %{}
    previous = known && known.status
    wanted = listed |> Enum.reject(fn {path, at} -> brought[path] == at end) |> Enum.sort()
    held = held(Workspace.memory(root))

    projected =
      Enum.reduce(wanted, held, fn {path, {size, _at}}, sizes -> Map.put(sizes, path, size) end)

    with :ok <- check_limits(projected) do
      {landed, problem, finding, aside} = bring(guest, root, wanted, held, secrets)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      status = %{
        files: map_size(listed),
        memories: with({size, _at} <- listed[@log], do: memories(size)),
        copied_at: now,
        changed_at: if(landed.changed?, do: now, else: previous && previous.changed_at),
        error: problem,
        set_aside: aside || (previous && previous.set_aside),
        skipped: skipped
      }

      {%{brought: Map.merge(Map.take(brought, Map.keys(listed)), landed.brought), status: status},
       finding}
    else
      {:error, over} -> {failed(known, full(root, over)), nil}
    end
  end

  # Why nothing more is copied, when the copy would pass what an import
  # takes: it only ever gains, so a VM that keeps making new names would
  # grow it without end, and an export that carries it would be refused.
  defp full(root, over),
    do:
      "Nothing more of the VM's memory was copied: MWT's copy in #{Workspace.memory(root)} would hold #{over}, more than an import takes. Move the memories set aside in it (memory.before-…) that you don't need out of it, and MWT copies it again."

  defp failed(known, message) do
    status =
      Map.merge(
        (known && known.status) ||
          %{files: 0, memories: nil, changed_at: nil, set_aside: nil, skipped: 0},
        %{error: message, copied_at: DateTime.utc_now() |> DateTime.truncate(:second)}
      )

    %{brought: (known && known.brought) || %{}, status: status}
  end

  # Host writes to one copy, one at a time: a copy before the VM stops may
  # meet the minute's copy still under way.
  defp with_copy(root, fun),
    do: :global.trans({{__MODULE__, root}, self()}, fun, [node()], :infinity)

  # The VM's files, as `@list` printed them: those the copy takes by path,
  # and how many it skipped for their names.
  defp list(guest) do
    words = ["python3", "-I", "-c", @list, guest.place.(@vm)]

    case FolderSync.read(guest, words, @max_list) do
      {:ok, output} ->
        fields = :binary.split(output, <<0>>, [:global])
        parse_list(fields, %{}, 0)

      {:error, message} ->
        {:error, "The VM's memory couldn't be listed: " <> message}
    end
  end

  defp parse_list([""], listed, skipped), do: {:ok, listed, skipped}
  defp parse_list([], listed, skipped), do: {:ok, listed, skipped}

  defp parse_list([size, mtime, path | rest], listed, skipped) do
    with {size, ""} <- Integer.parse(size),
         {mtime, ""} <- Integer.parse(mtime),
         true <- String.valid?(path) and copied_path?(path) do
      parse_list(rest, Map.put(listed, path, {size, mtime}), skipped)
    else
      _skipped -> parse_list(rest, listed, skipped + 1)
    end
  end

  defp parse_list(_torn, _listed, _skipped), do: {:error, "The VM's memory listed itself torn"}

  # Reads `wanted` from the VM in batches and lands each file in the copy,
  # whose files `held` are, by path, with their sizes. Stops at the first
  # batch that fails, or holds a real value, and at a file that would take
  # the copy past what an import takes (one that grew since the list).
  defp bring(guest, root, wanted, held, secrets) do
    acc = %{
      brought: %{},
      changed?: false,
      aside: nil,
      problem: nil,
      finding: nil,
      held: held,
      bytes: held |> Map.values() |> Enum.sum()
    }

    acc =
      wanted
      |> batches()
      |> Enum.reduce_while(acc, fn batch, acc ->
        case read(guest, batch) do
          {:ok, contents} ->
            case Enum.find_value(contents, &value_in(&1, secrets)) do
              {:value, grant, path} ->
                {:halt,
                 %{
                   acc
                   | problem:
                       "Nothing more of the VM's memory was copied: #{path} holds #{grant}'s real value, which nothing in the VM should have.",
                     finding: {:value, grant, path}
                 }}

              nil ->
                acc = Enum.reduce(contents, acc, &land(root, batch, &1, &2))
                if acc.problem, do: {:halt, acc}, else: {:cont, acc}
            end

          {:error, message} ->
            {:halt, %{acc | problem: message}}
        end
      end)

    {acc, acc.problem, acc.finding, acc.aside}
  end

  defp value_in({_path, nil}, _secrets), do: nil

  defp value_in({path, data}, secrets) do
    case Secrets.find(secrets, data) do
      {:value, grant} -> {:value, grant, path}
      _none -> nil
    end
  end

  defp batches(wanted) do
    wanted
    |> Enum.chunk_while(
      {[], 0},
      fn {_path, {size, _at}} = entry, {batch, bytes} ->
        if batch != [] and (bytes + size > @batch_bytes or length(batch) >= @batch_files),
          do: {:cont, Enum.reverse(batch), {[entry], size}},
          else: {:cont, {[entry | batch], bytes + size}}
      end,
      fn
        {[], _bytes} -> {:cont, {[], 0}}
        {batch, _bytes} -> {:cont, Enum.reverse(batch), {[], 0}}
      end
    )
    |> Enum.map(&{&1, Enum.sum_by(&1, fn {_path, {size, _at}} -> size end)})
  end

  # One batch, as `@read` prints it: each path asked, in order, with its
  # bytes, or nil when it was gone.
  defp read(guest, {batch, bytes}) do
    paths = Enum.map(batch, &elem(&1, 0))
    words = ["python3", "-I", "-c", @read, guest.place.(@vm) | paths]

    case FolderSync.read(guest, words, bytes + @grown + 64 * length(paths) + 1024) do
      {:ok, output} ->
        case parse_read(output, paths, []) do
          {:ok, contents} -> {:ok, contents}
          :error -> {:error, "The VM's memory answered out of turn"}
        end

      {:error, message} ->
        {:error, "The VM's memory couldn't be read: " <> message}
    end
  end

  defp parse_read("", [], contents), do: {:ok, Enum.reverse(contents)}

  defp parse_read(output, [path | rest], contents) do
    prefix = path <> <<0>>

    with true <- String.starts_with?(output, prefix),
         after_path =
           binary_part(output, byte_size(prefix), byte_size(output) - byte_size(prefix)),
         [size, tail] <- :binary.split(after_path, <<0>>) do
      if size == "-" do
        parse_read(tail, rest, [{path, nil} | contents])
      else
        with {size, ""} <- Integer.parse(size),
             true <- size <= byte_size(tail) do
          data = binary_part(tail, 0, size)

          parse_read(binary_part(tail, size, byte_size(tail) - size), rest, [
            {path, data} | contents
          ])
        else
          _ -> :error
        end
      end
    else
      _ -> :error
    end
  end

  defp parse_read(_output, _paths, _contents), do: :error

  # One file of a batch into the copy (`land_file/4`). A file the VM no
  # longer has stays as it is; after one that failed, none lands.
  defp land(_root, _batch, _content, %{problem: problem} = acc) when is_binary(problem), do: acc
  defp land(_root, _batch, {_path, nil}, acc), do: acc

  defp land(root, {batch, _bytes}, {path, data}, acc) do
    {^path, at} = List.keyfind(batch, path, 0)
    held = Map.put(acc.held, path, byte_size(data))
    bytes = acc.bytes - Map.get(acc.held, path, 0) + byte_size(data)

    with :ok <- check_limits(map_size(held), bytes) do
      landed = %{acc | brought: Map.put(acc.brought, path, at), held: held, bytes: bytes}

      case land_file(root, path, data, acc.aside) do
        :same -> landed
        :ok -> %{landed | changed?: true}
        {:aside, aside} -> %{landed | changed?: true, aside: aside}
        {:error, message} -> %{acc | problem: message}
      end
    else
      {:error, over} -> %{acc | problem: full(root, over)}
    end
  end

  # One file into the copy: the same, nothing; grown, its new bytes;
  # changed otherwise, the old one set aside first, into `aside` (this
  # copy's folder for it, nil until one is needed).
  defp land_file(root, path, data, aside) do
    copy = Workspace.memory(root)
    target = Path.join(copy, path)

    with :ok <- folders(copy, Path.dirname(path)) do
      case existing(target) do
        {:ok, ^data} ->
          :same

        {:ok, old} ->
          if prefix?(old, data) do
            write(target, data)
          else
            with {:ok, aside} <- aside(root, aside),
                 :ok <- set_aside(target, aside, path),
                 :ok <- write(target, data),
                 do: {:aside, aside}
          end

        :none ->
          write(target, data)

        {:error, _} = error ->
          error
      end
    end
  end

  # Every folder from the copy down to `dir`, real folders, yours alone
  # (0700): made when missing, one made before that others could open
  # closed to them, a link or a file in the way refused.
  defp folders(copy, dir) do
    parts = if dir == ".", do: [], else: Path.split(dir)

    Enum.reduce_while([copy | Enum.scan(parts, copy, &Path.join(&2, &1))], :ok, fn folder, :ok ->
      made =
        case File.lstat(folder, [:raw]) do
          {:ok, %File.Stat{type: :directory, mode: mode}} when Bitwise.band(mode, 0o077) == 0 ->
            :ok

          {:ok, %File.Stat{type: :directory}} ->
            File.chmod(folder, 0o700)

          {:error, :enoent} ->
            with :ok <- File.mkdir(folder), do: File.chmod(folder, 0o700)

          _other ->
            :link
        end

      case made do
        :ok ->
          {:cont, :ok}

        :link ->
          {:halt,
           {:error, "#{folder} isn't a folder MWT made, so the VM's memory isn't copied there"}}

        {:error, reason} ->
          {:halt, {:error, "#{folder} couldn't be made: #{:file.format_error(reason)}"}}
      end
    end)
  end

  # The files of the copy at `copy` an export carries, by path, with their
  # sizes: OptMem's layout (`copied_path?/1`), plain files in real folders.
  # A few folders listed, a look at each file, none read.
  defp held(copy) do
    for folder <- names(copy),
        memory_folder?(folder),
        match?({:ok, %File.Stat{type: :directory}}, File.lstat(Path.join(copy, folder), [:raw])),
        path <- layout(copy, folder),
        {:ok, %File.Stat{type: :regular, size: size}} <- [
          File.lstat(Path.join(copy, path), [:raw])
        ],
        into: %{},
        do: {path, size}
  end

  defp layout(copy, folder) do
    trees =
      for size <- names(Path.join([copy, folder, "TREE"])),
          Regex.match?(@tree, size),
          do: "#{folder}/TREE/#{size}"

    ["#{folder}/LOG.txt", "#{folder}/config" | trees]
  end

  # The names in the folder `dir`, none when it isn't a real folder.
  defp names(dir) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(dir, [:raw]),
         {:ok, names} <- :file.list_dir_all(dir) do
      for name <- names, is_list(name), do: List.to_string(name)
    else
      _none -> []
    end
  end

  defp existing(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        case Files.read(path) do
          {:ok, data} -> {:ok, data}
          {:error, reason} -> {:error, "#{path} couldn't be read: #{:file.format_error(reason)}"}
        end

      {:error, :enoent} ->
        :none

      _other ->
        {:error, "#{path} isn't a file MWT wrote, so it is left as it is"}
    end
  end

  # Written beside, then renamed into place: a reader sees the file whole,
  # old or new. Read-only, so nothing here writes into it by mistake.
  defp write(target, data) do
    temp = Path.join(Path.dirname(target), ".#{Path.basename(target)}.mwt-new")

    with :ok <- Files.write(temp, data),
         :ok <- File.chmod(temp, 0o444),
         :ok <- File.rename(temp, target) do
      :ok
    else
      {:error, reason} ->
        Files.rm(temp)
        {:error, "#{target} couldn't be written: #{:file.format_error(reason)}"}
    end
  end

  # This copy's folder for what it sets aside: one per copy, made when the
  # first file needs it; none once there are `@max_set_aside`.
  defp aside(_root, aside) when is_binary(aside), do: {:ok, aside}

  defp aside(root, nil) do
    kept = Path.wildcard(Path.join(root, "optmem.before-*"))

    if length(kept) >= @max_set_aside do
      {:error,
       "The VM changed its memory in a way that isn't a new note, and #{@max_set_aside} copies set aside wait in #{root} already: move or remove some, and MWT copies it again."}
    else
      {:ok, unique(Path.join(root, "optmem.before-" <> stamp()))}
    end
  end

  # The file at `from` into the folder `aside`, at `path` there.
  defp set_aside(from, aside, path) do
    with :ok <- folders(aside, Path.dirname(path)) do
      case File.rename(from, Path.join(aside, path)) do
        :ok ->
          :ok

        {:error, reason} ->
          {:error, "#{from} couldn't be set aside: #{:file.format_error(reason)}"}
      end
    end
  end

  defp stamp, do: Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%S")

  defp unique(base) do
    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> base
      n -> "#{base}-#{n}"
    end)
    |> Enum.find(&(not File.exists?(&1)))
  end

  # ---------------------------------------------------------------- back in

  @doc """
  At boot: when the VM behind `guest` has no memory, or an empty one, it
  takes the copy in the workspace at `root`, its memory and the memories it
  had set aside. `{:ok, count}` with how many memories went in; `:none`
  when there is no copy, or the VM has a memory.
  """
  @spec restore(map(), Path.t() | nil) :: {:ok, non_neg_integer()} | :none | {:error, String.t()}
  def restore(_guest, nil), do: :none

  def restore(guest, root) do
    copy = Workspace.memory(root)
    log = Path.join([@vm, "memory", "LOG.txt"])

    with {:ok, %File.Stat{type: :regular, size: size}} when size > 0 <-
           File.lstat(Path.join(copy, @log)),
         {:ok, "none" <> _} <-
           guest.exec.([
             "sh",
             "-c",
             ~s([ -s "$1" ] && echo there || echo none),
             "mwt",
             guest.place.(log)
           ]) do
      incoming = Path.join(@vm, "memory.restore")

      result =
        with_copy(root, fn ->
          with {:ok, _} <- guest.exec.(["rm", "-rf", "--", guest.place.(incoming)]),
               :ok <- FolderSync.copy(copy, guest, incoming) do
            swap(guest, incoming, "restore")
          end
        end)

      case result do
        :ok -> {:ok, memories(size)}
        {:error, :has_memory} -> :none
        {:error, message} -> {:error, "Copying the VM's memory back into it failed: #{message}"}
      end
    else
      {:ok, _there} ->
        :none

      {:error, message} when is_binary(message) ->
        {:error, "The VM's memory couldn't be looked at: #{message}"}

      _no_copy ->
        :none
    end
  end

  @doc """
  Replaces the VM's memory with a copy of yours, through the VM behind
  `guest`, and returns how many memories the copy holds. What the VM had is
  moved aside there, never deleted.
  """
  @spec seed(map(), Path.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def seed(guest, source \\ host_memory()) do
    with {:ok, copy, count} <- snapshot(source) do
      incoming = Path.join(@vm, "memory.incoming")

      try do
        with {:ok, _} <- guest.exec.(["rm", "-rf", "--", guest.place.(incoming)]),
             :ok <- FolderSync.copy(copy, guest, incoming),
             :ok <- swap(guest, incoming, "aside") do
          {:ok, count}
        else
          {:error, message} -> {:error, "Copying your memory into the VM failed: #{message}"}
        end
      after
        File.rm_rf(Path.dirname(copy))
      end
    end
  end

  @doc """
  Starts the VM's memory empty, behind `guest`, losing nothing: MWT's copy
  in the workspace at `root` (nil: none) is set aside whole, beside it
  (`optmem.before-STAMP/`), then what the VM remembers, there, under memo's
  lock (`memory.before-STAMP/`). Neither comes back at boot: the boot
  script gives the VM an empty memory. `{:ok, aside}`, where the copy went,
  nil when there was none.
  """
  @spec start_empty(map(), Path.t() | nil) :: {:ok, Path.t() | nil} | {:error, String.t()}
  def start_empty(guest, root) do
    incoming = Path.join(@vm, "memory.incoming")

    # The copy first: a VM whose memory is empty takes it at its next boot.
    copy_aside =
      if root, do: with_copy(root, fn -> set_copy_aside(root, Workspace.memory(root)) end)

    with {:ok, aside} <- copy_aside || {:ok, nil},
         {:ok, _} <- guest.exec.(["rm", "-rf", "--", guest.place.(incoming)]),
         :ok <- swap(guest, incoming, "aside") do
      {:ok, aside}
    else
      {:error, message} -> {:error, "Starting the VM's memory empty failed: #{message}"}
    end
  end

  @doc """
  The VM's memory at boot, behind `guest`, as you chose (`how`), MWT's copy
  in the workspace at `root` (nil while there is none):

    * `:mine` - a copy of yours takes its place (`seed/2`);
    * `:empty` - it starts empty, it and the copy set aside
      (`start_empty/2`), and nothing comes back;
    * `:keep` - it keeps its own, and takes the copy when it has none
      (`restore/2`), unless OptMem is off (`optmem?`): then MWT puts
      nothing of the copy in the VM.
  """
  @spec at_boot(map(), Path.t() | nil, :keep | :mine | :empty, boolean()) :: %{
          seed: nil | {:ok, non_neg_integer()} | {:error, String.t()},
          emptied: nil | {:ok, Path.t() | nil} | {:error, String.t()},
          restored: :none | {:ok, non_neg_integer()} | {:error, String.t()}
        }
  def at_boot(guest, root, how, optmem?)

  def at_boot(guest, _root, :mine, _optmem?),
    do: %{seed: seed(guest), emptied: nil, restored: :none}

  def at_boot(guest, root, :empty, _optmem?),
    do: %{seed: nil, emptied: start_empty(guest, root), restored: :none}

  def at_boot(guest, root, :keep, optmem?),
    do: %{seed: nil, emptied: nil, restored: if(optmem?, do: restore(guest, root), else: :none)}

  # Your memory as it is under memo's lock: memo holds .lock while it reads
  # or writes, so a copy under it never catches a note half written.
  defp snapshot(source) do
    if File.regular?(Path.join(source, "LOG.txt")) do
      # Where only you can read it: it is your memory.
      dir = Scratch.dir!("mwt-memory")
      copy = Path.join(dir, "memory")
      File.mkdir!(copy)

      parts =
        for name <- @shared, File.exists?(Path.join(source, name)), do: Path.join(source, name)

      case MWTClient.Executable.cmd(
             "flock",
             [Path.join(source, ".lock"), "cp", "-a" | parts] ++ [copy],
             stderr_to_stdout: true
           ) do
        {_, 0} ->
          {:ok, copy, memories(File.stat!(Path.join(copy, "LOG.txt")).size)}

        {output, status} ->
          File.rm_rf(dir)
          {:error, "copying your memory failed (#{status}): #{String.trim(output)}"}
      end
    else
      {:error, "there is no OptMem memory at #{source} to copy"}
    end
  end

  defp swap(guest, incoming, mode) do
    args = [guest.place.(@vm), guest.place.(incoming), stamp(), mode]

    case guest.exec.(["python3", "-I", "-c", @swap | args]) do
      {:ok, _} ->
        :ok

      {:error, text} ->
        if String.contains?(text, @has_memory), do: {:error, :has_memory}, else: {:error, text}
    end
  end

  # ---------------------------------------------------------------- export

  @doc """
  The copy in the workspace at `root`, as an export holds it: each file it
  takes, by path. Nothing when there is none; an error, read nothing, when
  it holds more than an import takes (one made before MWT held it to that).
  """
  @spec read_copy(Path.t() | nil) :: {:ok, %{String.t() => binary()}} | {:error, String.t()}
  def read_copy(nil), do: {:ok, %{}}

  def read_copy(root) do
    with_copy(root, fn ->
      copy = Workspace.memory(root)
      held = held(copy)

      case check_limits(held) do
        :ok ->
          Enum.reduce_while(held, {:ok, %{}}, fn {path, _size}, {:ok, files} ->
            full = Path.join(copy, path)

            case Files.read(full) do
              {:ok, data} -> {:cont, {:ok, Map.put(files, path, data)}}
              {:error, reason} -> {:halt, {:error, "#{full}: #{:file.format_error(reason)}"}}
            end
          end)

        {:error, over} ->
          {:error,
           "MWT's copy of the VM's memory in #{copy} holds #{over}, more than an import takes. Move the memories set aside in it (memory.before-…) that you don't need out of it, and export again."}
      end
    end)
  end

  @doc """
  An import's copy, `files` by path, into the workspace at `root`.

  `:merge` loses nothing and changes nothing the second time: with no
  memory here, the import becomes the copy; with one whose log the
  import's extends, the import's files land as a copy out's would; with
  one that holds the import's log already, only the files it lacks come.
  An import whose log went another way, or that would take the copy past
  what an import takes (`check_limits/1`), is kept whole beside the copy,
  in `optmem.imported-STAMP/`. `:replace` sets the copy aside whole, in
  `optmem.before-STAMP/`, and the import takes its place.

  The VM's own memory isn't touched: a VM whose memory is empty takes the
  copy at its next start.
  """
  @spec take_in(Path.t(), %{String.t() => binary()}, :merge | :replace) ::
          :ok | {:error, String.t()}
  def take_in(_root, files, :merge) when map_size(files) == 0, do: :ok

  def take_in(root, files, mode) do
    with_copy(root, fn ->
      copy = Workspace.memory(root)

      case {mode, existing(Path.join(copy, @log)), files[@log]} do
        {:replace, _, _} ->
          with {:ok, _aside} <- set_copy_aside(root, copy), do: put_files(copy, files)

        {:merge, {:error, message}, _} ->
          {:error, message}

        {:merge, here, theirs} ->
          here = with({:ok, data} <- here, do: data, else: (_ -> ""))
          theirs = theirs || ""
          held = held(copy)
          sizes = Map.new(files, fn {path, data} -> {path, byte_size(data)} end)

          cond do
            prefix?(theirs, here) and check_limits(Map.merge(sizes, held)) == :ok ->
              files
              |> Map.reject(fn {path, _data} -> File.exists?(Path.join(copy, path)) end)
              |> then(&put_files(copy, &1))

            prefix?(here, theirs) and check_limits(Map.merge(held, sizes)) == :ok ->
              files
              |> Enum.sort()
              |> Enum.reduce_while({:ok, nil}, fn {path, data}, {:ok, aside} ->
                case land_file(root, path, data, aside) do
                  {:aside, aside} -> {:cont, {:ok, aside}}
                  {:error, message} -> {:halt, {:error, message}}
                  _same_or_ok -> {:cont, {:ok, aside}}
                end
              end)
              |> then(fn
                {:ok, _aside} -> :ok
                error -> error
              end)

            true ->
              put_files(unique(Path.join(root, "optmem.imported-" <> stamp())), files)
          end
      end
    end)
  end

  defp prefix?(short, long),
    do: byte_size(short) <= byte_size(long) and binary_part(long, 0, byte_size(short)) == short

  # The copy, whole, beside it in `optmem.before-STAMP/`: where it went, nil
  # when there was none.
  defp set_copy_aside(root, copy) do
    aside = unique(Path.join(root, "optmem.before-" <> stamp()))

    case File.rename(copy, aside) do
      :ok -> {:ok, aside}
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, "#{copy} couldn't be set aside: #{:file.format_error(reason)}"}
    end
  end

  defp put_files(copy, files) do
    files
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {path, data}, :ok ->
      with :ok <- folders(copy, Path.dirname(path)),
           :ok <- write(Path.join(copy, path), data) do
        {:cont, :ok}
      else
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  # ---------------------------------------------------------------- before 2026-11-16

  @doc """
  Copies the VM's memory, kept in `folder` here by a VM made before
  2026-11-16, into the VM behind `guest`, when the VM has none of its own
  yet (no log, or an empty one). The folder is then renamed aside, kept.
  """
  @spec move_in(map(), Path.t()) :: :moved | :none | {:error, String.t()}
  def move_in(guest, folder) do
    log = guest.place.(Path.join([@vm, "memory", "LOG.txt"]))

    with true <- File.regular?(Path.join([folder, "memory", "LOG.txt"])),
         {:ok, "none" <> _} <-
           guest.exec.(["sh", "-c", ~s([ -s "$1" ] && echo there || echo none), "mwt", log]),
         :ok <- FolderSync.copy(folder, guest, @vm) do
      File.rename!(folder, "#{folder}.moved-#{stamp()}")
      :moved
    else
      false -> :none
      {:ok, _there} -> :none
      {:error, message} -> {:error, "Moving the VM's memory onto its disk failed: #{message}"}
    end
  end
end
