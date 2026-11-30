defmodule MWTClient.Sandbox.FolderSync do
  @moduledoc """
  Folders of this machine, copied into the VM: one way, from here to the
  VM's own storage, when asked. Nothing of them is mounted from here, and
  nothing of a copy ever comes back. Two kinds of copy use it:

    * `:share` - a shared folder of yours, kept in its store on the VM's
      work disk and shown read-only at the same path
      (`MWTClient.Sandbox.ShareMounts`). A git working tree in it (a
      folder holding `.git`, a folder or a file) is never copied: it
      reaches the VM as a project, by git (`MWTClient.Sandbox.Mirror`), so
      what a repository keeps beside its code (`.env`, ignored secrets,
      `.git` itself) stays on your machine. A share is synced when it is
      added, when the VM starts, from its Sync button, and by an agent's
      `mwt sync` (`MWTClient.Sandbox.Server.ShareSync`): between those,
      the VM has it as it was then.
    * `:mwt` - a folder of MWT's own, such as `/mnt/mwt`
      (`MWTClient.Sandbox.Inbox`): copied whole, each time MWT changes it.

  The VM never changes a copy on purpose: a share's is read-only there, and
  MWT's own is MWT's. So what is in a copy and not as MWT sent it is simply
  replaced: there is no other side to keep.

  Everything else is copied: files, folders, and symlinks as links, never
  followed. One sync of a folder (`sync/4`):

    1. **Scan** it here, with `lstat` only, and compare it with what MWT
       last sent to this VM (`sent`): kind, size and modification time to
       the second, a link's target. A file changed in the last 2 s is sent
       again next time, until it settles; one whose change time or inode
       moved since the last scan is sent even when its size and time agree.
    2. **Compare the whole copy** with what the VM really has (`find
       -printf` there) at the first sync after a start, and after a
       failure; in between, what MWT sent is what the VM has.
    3. **Clear the way** (a bash script in the VM): what you deleted is
       removed, and what is in the way of what comes in.
    4. **Send** the changed files: `tar` here into `tar -x` there, through
       `msb exec --stream`, into `.mwt-incoming` beside them, then each is
       renamed into place. A program in the VM sees a file whole, the old
       one or the new, never half written.

  A file that can't be sent stays out of that one sync, never the whole of
  it: one gone or replaced since the scan (an editor's swap file, an office
  suite's lock file) counts as changed, and one that can't be read here
  (`unread` in the status, by name) is tried again at the next sync. Both
  are unknown in what was sent; everything else that went counts as sent.

  `copy/3` is steps 1 and 4 alone, for a folder sent once into an empty
  place (your memory, `MWTClient.Sandbox.Memory`).

  A share holds at most 400,000 files and folders, and at most the size
  its sync is given (`:max_bytes`, half the VM's work disk); more is an
  error, and nothing of it is sent. MWT reads from the VM only that file
  list, at most 192 MiB and 800,000 entries of it, and the first 64 KiB of
  any errors; nothing it sends is run here. What was sent is kept per VM in
  `~/.mwt_client/<id>/sandbox/sync/`, so after a restart of MWT only what
  changed is sent.

  The guest map (`MWTClient.Sandbox.Guest`) gives `exec`, `stream` (the
  words that run a command in the VM with its input and output streamed)
  and `place` (where a path of the VM is for this machine), so tests copy
  into a folder of this machine.
  """

  alias MWTClient.Sandbox.{Bounded, Scratch, ShareMounts, Shown}

  @max_entries 400_000
  # What a sync takes unless told (`:max_bytes`): the server gives half the
  # VM's work disk, where the copies are kept.
  @max_bytes 32 * 1024 * 1024 * 1024
  @settle_seconds 2
  # A step in the VM; sending the files may take longer, a first copy of a
  # large share above all.
  @seconds 600
  @send_seconds 3_600
  # What `@send` exits with when the host's tar couldn't read some file it
  # was given (its own exit 2), the VM having taken all the rest.
  @unread_status 3
  @max_list 192 * 1024 * 1024
  # The VM's copy may hold more than the folder (what it added itself),
  # but not without end: its list is parsed into memory.
  @max_listed 2 * @max_entries
  # What MWT takes of a step's errors, and shows of them.
  @error_bytes 64 * 1024
  @error_shown 2 * 1024
  # Where a send lands in the VM before each file is renamed into place,
  # inside the copy so the rename stays on one file system. Never copied.
  @stage ".mwt-incoming"

  @typedoc "One path of a folder: a file, a folder or a symlink."
  @type entry :: {:file, non_neg_integer(), integer()} | {:link, binary()} | :dir | :unknown

  @typedoc "Whose folder a copy is: yours (`:share`), or MWT's own (`:mwt`)."
  @type kind :: :share | :mwt

  @typedoc """
  What MWT knows of one folder's copy in one VM: the folder here (`path`),
  where the copy is in the VM (`to`) and its kind.
  """
  @type record :: %{
          path: Path.t(),
          to: Path.t(),
          kind: kind(),
          vm: String.t(),
          sent: %{binary() => entry()} | nil,
          stamps: %{binary() => {integer(), integer()}},
          checked_at: integer() | nil,
          status: status()
        }

  @typedoc """
  What the pages show of a record: the folder as the last sync found it,
  what that sync `sent` and `removed`, and how many of its files were
  `unsettled`: changed in the 2 s before, or while they were sent, so
  maybe caught half written. Those go again at the next sync. The files
  `held` back: not sent, with why (`:hold` in `sync/4`). And the files
  `unread`: still there, but this machine wouldn't let MWT read them (a
  file only root may read), with why; tried again at each sync.
  """
  @type status :: %{
          files: non_neg_integer(),
          bytes: non_neg_integer(),
          trees: [binary()],
          project?: boolean(),
          synced_at: DateTime.t() | nil,
          changed_at: DateTime.t() | nil,
          error: String.t() | nil,
          sent: non_neg_integer(),
          removed: non_neg_integer(),
          unsettled: non_neg_integer(),
          held: [%{path: binary(), why: String.t()}],
          unread: [%{path: binary(), why: String.t()}]
        }

  @typedoc """
  What a sync is doing, as it goes, for the pages: looking at the folder
  here, comparing with the VM's copy, or sending files (how many, how
  many bytes).
  """
  @type phase :: :scanning | :comparing | {:sending, non_neg_integer(), non_neg_integer()}

  # The VM's side, step 2: every path of the copy, with its kind, size,
  # modification time and link target, but a send under way. Its folder is
  # made when missing.
  @list """
  set -e
  mkdir -p -- "$1"
  cd -- "$1"
  find . -mindepth 1 -path ./#{@stage} -prune -o -printf '%y\\0%s\\0%T@\\0%l\\0%P\\0' 2>/dev/null
  """

  # The VM's side, step 3. Each record, NUL-separated: the action (del, or
  # put-f, put-l, put-d for what comes next), the path, and what MWT
  # expects there: kind (f, l, d, - for nothing, ? for anything), size,
  # modification time and link target. What isn't as expected is removed:
  # the VM doesn't change a copy, so it is a send cut short or a planted
  # file. A file or link about to be replaced by one stays: the send renames
  # over it.
  @prepare ~S"""
  set -u
  root=$1
  mkdir -p -- "$root"
  aside() { rm -rf -- "$root/$1"; }
  while IFS= read -r -d '' action && IFS= read -r -d '' path && IFS= read -r -d '' kind &&
    IFS= read -r -d '' size && IFS= read -r -d '' mtime && IFS= read -r -d '' target; do
    p=$root/$path
    if [ -L "$p" ]; then now=l
    elif [ -d "$p" ]; then now=d
    elif [ -f "$p" ]; then now=f
    elif [ -e "$p" ]; then now=o
    else continue
    fi
    same=0
    if [ "$kind" = "?" ]; then same=1
    elif [ "$now" = "$kind" ]; then
      case $now in
        f) [ "$(stat -c '%s %Y' -- "$p")" = "$size $mtime" ] && same=1 ;;
        l) [ "$(readlink -- "$p")" = "$target" ] && same=1 ;;
        d) same=1 ;;
      esac
    fi
    if [ "$same" = 0 ]; then aside "$path"; continue; fi
    case $action:$now in
      put-d:d | put-[fl]:[fl]) ;;
      *:d) rmdir -- "$p" 2>/dev/null || aside "$path" ;;
      *) rm -f -- "$p" ;;
    esac
  done
  """

  # The VM's side, step 4: the tar stream on its input, unpacked into the
  # staging folder, then moved into place: folders first (made when
  # missing, with the mode sent), then every file and link, each with one
  # rename, which replaces what is there whole.
  @receive ~S"""
  set -euo pipefail
  root=$1 stage=$1/$2
  mkdir -p -- "$root"
  rm -rf -- "$stage"
  mkdir -- "$stage"
  tar -x -f - -C "$stage" --no-same-owner
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -c "$3" "$root" "$stage"
    rm -rf -- "$stage"
    exit
  fi
  cd -- "$stage"
  mapfile -d '' dirs < <(find . -mindepth 1 -type d -printf '%P\0')
  mapfile -d '' rest < <(find . -mindepth 1 ! -type d -printf '%P\0')
  for d in "${dirs[@]}"; do
    if [ ! -d "$root/$d" ]; then
      mkdir -- "$root/$d"
      chmod --reference="$d" -- "$root/$d"
    fi
  done
  for f in "${rest[@]}"; do mv -fT -- "$f" "$root/$f"; done
  cd /
  rm -rf -- "$stage"
  """

  # Standard images have Python. A single process checks the destination
  # manifest, using bytes so non-UTF-8 names and link targets round-trip.
  @prepare_python ~S"""
  import os
  import shutil
  import stat
  import sys

  def fields(stream):
      rest = b""
      for chunk in iter(lambda: stream.read(65536), b""):
          *complete, rest = (rest + chunk).split(b"\0")
          yield from complete
      if rest:
          raise ValueError("incomplete sync manifest")

  root = os.fsencode(sys.argv[1])
  os.makedirs(root, exist_ok=True)
  manifest = fields(sys.stdin.buffer)
  for action in manifest:
      path, expected, size, mtime, target = [next(manifest) for _ in range(5)]
      path = os.path.join(root, path)
      try:
          info = os.lstat(path)
      except (FileNotFoundError, NotADirectoryError):
          continue
      mode = info.st_mode
      if stat.S_ISLNK(mode):
          kind = b"l"
          matches = os.readlink(path) == target
      elif stat.S_ISDIR(mode):
          kind = b"d"
          matches = True
      elif stat.S_ISREG(mode):
          kind = b"f"
          seconds = info.st_mtime_ns // 1_000_000_000
          matches = str(info.st_size).encode() == size and str(seconds).encode() == mtime
      else:
          kind = b"o"
          matches = False

      if expected == b"?" or (kind == expected and matches):
          if (action == b"put-d" and kind == b"d") or (
              action in (b"put-f", b"put-l") and kind in (b"f", b"l")
          ):
              continue
      if kind == b"d":
          shutil.rmtree(path)
      else:
          os.unlink(path)
  """

  # The staged directories are visited before their children. Directory
  # symlinks are renamed like files, without walking into their targets.
  @place_python ~S"""
  import os
  import stat
  import sys

  root, stage = map(os.fsencode, sys.argv[1:])
  for current, dirs, files in os.walk(stage, followlinks=False):
      dest = os.path.join(root, os.path.relpath(current, stage))
      for name in dirs[:]:
          source = os.path.join(current, name)
          target = os.path.join(dest, name)
          info = os.lstat(source)
          if stat.S_ISLNK(info.st_mode):
              dirs.remove(name)
              files.append(name)
          elif not os.path.isdir(target):
              os.mkdir(target)
              os.chmod(target, stat.S_IMODE(info.st_mode))
      for name in files:
          os.replace(os.path.join(current, name), os.path.join(dest, name))
  """

  @prepare_command ~S"""
                   if command -v python3 >/dev/null 2>&1; then
                     exec python3 -I -c "$2" "$1"
                   fi
                   """ <> @prepare

  # This machine's side, step 4: the files named in a list, sent as a tar
  # stream into the command that follows. tar ends with 1 when a file
  # changed while it read it: what it sent shows as changed next time. It
  # ends with 2 when it couldn't read one at all (gone since the scan), and
  # goes on with the rest: with the VM's side done, that is exit 3
  # (`@unread_status`), for `arrived/6` to tell which file it was.
  @send ~S"""
  set -u
  share=$1 list=$2
  shift 2
  tar -C "$share" --null --verbatim-files-from --no-recursion --hard-dereference \
    --format=gnu -c -f - -T "$list" 2>"$MWT_ERRORS" | "$@"
  status=("${PIPESTATUS[@]}")
  [ "${status[1]}" -eq 0 ] || exit 1
  case ${status[0]} in
    0 | 1) exit 0 ;;
    2) exit 3 ;;
    *) exit 1 ;;
  esac
  """

  @doc """
  A record for a folder MWT hasn't synced for this VM yet: a shared folder,
  into its store (`MWTClient.Sandbox.ShareMounts.store/1`), unless `opts`
  say otherwise (`to:`, `kind:`).
  """
  @spec new(Path.t(), String.t(), keyword()) :: record()
  def new(path, vm, opts \\ []) do
    %{
      path: path,
      to: Keyword.get_lazy(opts, :to, fn -> ShareMounts.store(path) end),
      kind: Keyword.get(opts, :kind, :share),
      vm: vm,
      sent: nil,
      stamps: %{},
      checked_at: nil,
      status: %{
        files: 0,
        bytes: 0,
        trees: [],
        project?: false,
        synced_at: nil,
        changed_at: nil,
        error: nil,
        sent: 0,
        removed: 0,
        unsettled: 0,
        held: [],
        unread: []
      }
    }
  end

  @doc """
  One sync of the folder of `record`: brings its copy in the VM behind
  `guest` up to date. `dir` holds what was sent, per folder and VM.
  Returns the record as it is after the sync; an error is in its status.

  ## Options

    * `:fresh` - the copy's place in the VM is known to be empty (a folder
      in memory just made at a start): everything is sent with a plain
      `tar -x`, which needs neither bash nor GNU tools there;
    * `:max_bytes` - the most a folder may hold;
    * `:progress` - called with each `t:phase/0` as the sync goes;
    * `:hold` - called with the folder, then each changed file's path in
      it and where it is here, before it is sent: nil sends it, a reason
      holds it back, unsent, until a sync finds it changed or let go;
    * `:open` - how a changed file is tried before it is sent, given where
      it is here: `:ok` when it can be read, else `{:error, reason}`. Opens
      it for reading unless a test says otherwise.
  """
  @spec sync(record(), map(), Path.t(), keyword()) :: record()
  def sync(record, guest, dir, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)
    clock = Keyword.get_lazy(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    fresh? = Keyword.get(opts, :fresh, false)
    progress = Keyword.get(opts, :progress, fn _phase -> :ok end)
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)
    hold = Keyword.get(opts, :hold)
    open = Keyword.get(opts, :open, &open_to_read/1)
    record = with_sent(record, dir)
    progress.(:scanning)

    case scan(record.path, now, record.kind, max_bytes) do
      {:ok, %{project?: true} = scan} ->
        status = %{record.status | project?: true, trees: scan.trees, files: 0, bytes: 0}
        %{record | status: %{status | error: nil, synced_at: DateTime.utc_now()}}

      {:ok, scan} ->
        record
        |> bring(scan, guest, dir, clock, fresh?, progress, {hold, open})
        |> then(fn record ->
          %{
            record
            | stamps: scan.stamps,
              status: %{record.status | trees: scan.trees, project?: false}
          }
        end)

      {:error, reason} ->
        put_in(record.status.error, explain(reason, max_bytes))
    end
  end

  # What was sent: from memory, else from the file kept for this VM, else
  # nothing, and then the whole copy is compared at once.
  defp with_sent(%{sent: sent} = record, _dir) when is_map(sent), do: record

  defp with_sent(record, dir) do
    case File.read(sent_file(dir, record.path)) do
      {:ok, bytes} ->
        case :erlang.binary_to_term(bytes, [:safe]) do
          %{vm: vm, sent: sent} when vm == record.vm and is_map(sent) ->
            %{record | sent: sent, checked_at: nil}

          _other ->
            %{record | sent: %{}, checked_at: nil}
        end

      {:error, _} ->
        %{record | sent: %{}, checked_at: nil}
    end
  rescue
    ArgumentError -> %{record | sent: %{}, checked_at: nil}
  end

  defp sent_file(dir, path) do
    hash = :crypto.hash(:sha256, path) |> Base.encode16(case: :lower) |> binary_part(0, 32)
    Path.join([dir, "sync", hash <> ".bin"])
  end

  defp bring(record, scan, guest, dir, clock, fresh?, progress, {hold, open}) do
    place = guest.place.(record.to)
    have = if fresh?, do: {:ok, %{}, clock}, else: have(record, guest, place, clock, progress)

    with {:ok, have, checked_at} <- have do
      # Excluded working trees aren't deletions. Their paths in the VM
      # stay outside this copy, even if they were sent before becoming a
      # repository or were already there at the first look.
      have =
        Map.reject(have, fn {path, _entry} ->
          Enum.any?(scan.trees, &(path == &1 or String.starts_with?(path, &1 <> "/")))
        end)

      %{send: changed, remove: remove} = plan(scan, record.sent, have, record.stamps)
      {changed, held} = held(changed, scan, record.path, hold)
      {changed, unread, gone} = readable(changed, scan, record.path, open)
      # Not sent this time, and unknown in what was: the next sync tries
      # each again, or takes one gone for removed. One gone that the VM
      # never had is simply not sent.
      skipped = Enum.filter(gone, &Map.has_key?(have, &1)) ++ Enum.map(unread, & &1.path)
      record = %{record | status: Map.merge(record.status, %{held: held, unread: unread})}

      if changed == [] and remove == [] do
        # A copy just compared whole is what MWT sent from now on.
        sent = unknown(have, skipped)
        if sent != record.sent, do: write_sent(dir, record, sent)
        done(record, scan, sent, checked_at, 0, 0)
      else
        expect = record.sent
        bytes = Enum.sum_by(changed, &size(scan.entries[&1]))
        progress.({:sending, length(changed), bytes})

        prepared =
          if fresh?,
            do: :ok,
            else: prepare(guest, place, changed, remove, scan, expect)

        with :ok <- prepared,
             outcome = transfer(guest, record.path, place, changed, fresh?),
             {:ok, sent, count} <- arrived(outcome, record.path, scan, changed, remove, have) do
          sent = unknown(sent, skipped)
          write_sent(dir, record, sent)
          done(record, scan, sent, checked_at, count, length(remove))
        else
          {:error, message} ->
            # What the VM holds is unsure now: compared whole next time,
            # and nothing being sent is taken for the VM's own change.
            sent = Enum.reduce(changed ++ skipped, record.sent, &Map.put(&2, &1, :unknown))
            %{record | sent: sent, checked_at: nil, status: %{record.status | error: message}}
        end
      end
    else
      {:error, message} ->
        %{record | checked_at: nil, status: %{record.status | error: message}}
    end
  end

  # What the VM's copy holds after a send, and how many files went: the
  # folder as scanned, but a path that changed while it was sent, which is
  # unknown. When the host's tar couldn't read a file it was given
  # (`{:partial, text}`), that file is one MWT finds changed now (gone, or
  # replaced, since `readable/4` opened it): the VM took every other. One
  # still as the scan saw it can't be told apart from those that arrived,
  # so a failure no changed file explains is the whole send's, as any
  # other: compared whole next time. Its cost: a file tar couldn't read for
  # a reason of the moment (a read error), in the same send as one that
  # went, counts as sent until it changes again.
  defp arrived(:ok, share, scan, changed, remove, have) do
    {sent, _moved} = after_send(share, scan, changed, remove, have)
    {:ok, sent, length(changed)}
  end

  defp arrived({:partial, text}, share, scan, changed, remove, have) do
    case after_send(share, scan, changed, remove, have) do
      {_sent, []} -> {:error, "The files couldn't be sent: " <> text}
      {sent, moved} -> {:ok, sent, length(changed) - length(moved)}
    end
  end

  defp arrived({:error, _message} = error, _share, _scan, _changed, _remove, _have), do: error

  defp unknown(sent, paths), do: Enum.reduce(paths, sent, &Map.put(&2, &1, :unknown))

  defp size({:file, size, _mtime}), do: size
  defp size(_other), do: 0

  # The changed files `hold` keeps back, out of what is sent: the VM keeps
  # what it had of them.
  defp held(changed, _scan, _share, nil), do: {changed, []}

  defp held(changed, scan, share, hold) do
    Enum.reduce(changed, {[], []}, fn path, {send, held} ->
      case scan.entries[path] do
        {:file, _size, _mtime} ->
          case hold.(share, path, Path.join(share, path)) do
            nil -> {[path | send], held}
            why -> {send, [%{path: path, why: why} | held]}
          end

        _folder_or_link ->
          {[path | send], held}
      end
    end)
    |> then(fn {send, held} -> {Enum.reverse(send), Enum.reverse(held)} end)
  end

  # The changed files that can go: each still the file the scan found,
  # opened for reading here before the send. One gone or replaced since
  # (`gone`) changed again; one this machine won't let MWT read (`unread`,
  # with why) would make the host's tar fail on it, and tar's exit says
  # only that some file failed, never which. So the list is checked here,
  # by name, rather than read from tar's own words: opening each file
  # costs a moment per file, a few seconds for the first copy of a large
  # folder. A file that fails between this and tar's read is told apart
  # after the send (`arrived/6`).
  defp readable(changed, scan, share, open) do
    Enum.reduce(changed, {[], [], []}, fn path, {send, unread, gone} ->
      case scan.entries[path] do
        {:file, _size, _mtime} ->
          if as_scanned?(share, path, scan) do
            case open.(Path.join(share, path)) do
              :ok -> {[path | send], unread, gone}
              {:error, reason} -> {send, [%{path: path, why: why_unread(reason)} | unread], gone}
            end
          else
            {send, unread, [path | gone]}
          end

        _folder_or_link ->
          {[path | send], unread, gone}
      end
    end)
    |> then(fn {send, unread, gone} ->
      {Enum.reverse(send), Enum.reverse(unread), Enum.reverse(gone)}
    end)
  end

  # Opened raw, past Erlang's file server, and closed at once. The file is
  # known to be a regular one (`as_scanned?/3`), so opening it can't wait
  # on a writer as a FIFO's would.
  defp open_to_read(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} -> :file.close(io)
      {:error, reason} -> {:error, reason}
    end
  end

  defp why_unread(reason) when is_atom(reason), do: to_string(:file.format_error(reason))
  defp why_unread(reason) when is_binary(reason), do: reason

  # What the VM's copy holds: what was sent, unless it was never compared
  # since the VM started, or the last sync failed.
  defp have(record, guest, place, clock, progress) do
    if record.checked_at != nil do
      {:ok, record.sent, record.checked_at}
    else
      progress.(:comparing)

      case read(guest, ["bash", "-c", @list, "mwt-sync", place], @max_list) do
        {:ok, output} ->
          case parse_list(output) do
            {:ok, have} ->
              {:ok, have, clock}

            {:error, :too_many} ->
              {:error,
               "The VM's copy couldn't be read: it holds more than #{@max_listed} files and folders"}
          end

        {:error, text} ->
          {:error, "The VM's copy couldn't be read: " <> text}
      end
    end
  end

  @doc """
  What to send and what to remove so the copy holding `have` becomes the
  folder as `scan` found it. `sent` and `stamps` are what MWT sent and the
  last scan's change times, to catch a change that kept size and time.
  """
  @spec plan(map(), map(), map(), map()) :: %{send: [binary()], remove: [binary()]}
  def plan(scan, sent, have, stamps) do
    send =
      for {path, entry} <- scan.entries,
          Map.get(have, path) != entry or Map.get(sent, path) == :unknown or
            MapSet.member?(scan.unsettled, path) or
            (Map.has_key?(stamps, path) and stamps[path] != scan.stamps[path]),
          do: path

    remove = for {path, _entry} <- have, not Map.has_key?(scan.entries, path), do: path
    %{send: Enum.sort(send), remove: remove}
  end

  defp prepare(guest, place, send, remove, scan, expect) do
    # Files and links first, then folders, deepest first, so a folder is
    # empty by the time it is removed; then what comes in.
    {dirs, others} = Enum.split_with(remove, &(Map.get(expect, &1) == :dir))
    dirs = Enum.sort_by(dirs, &(-depth(&1)))

    records =
      Enum.map(others ++ dirs, &record_line("del", &1, Map.get(expect, &1))) ++
        Enum.map(send, &record_line(put(scan.entries[&1]), &1, Map.get(expect, &1)))

    with_file(records, fn input ->
      words = guest.stream.(["bash", "-c", @prepare_command, "mwt-sync", place, @prepare_python])

      case run(["-c", ~s("$@" < "$MWT_INPUT"), "bash" | words], [{"MWT_INPUT", input}], guest) do
        {:ok, _output} ->
          :ok

        {:error, text} ->
          {:error, "The VM's copy couldn't be prepared: " <> text}
      end
    end)
  end

  defp put({:file, _, _}), do: "put-f"
  defp put({:link, _}), do: "put-l"
  defp put(:dir), do: "put-d"

  defp record_line(action, path, expected) do
    {kind, size, mtime, target} =
      case expected do
        nil -> {"-", "", "", ""}
        :unknown -> {"?", "", "", ""}
        :dir -> {"d", "", "", ""}
        {:link, target} -> {"l", "", "", target}
        {:file, size, mtime} -> {"f", "#{size}", "#{mtime}", ""}
      end

    Enum.map([action, path, kind, size, mtime, target], &[&1, 0])
  end

  defp transfer(guest, share, place, paths, fresh? \\ false)

  defp transfer(_guest, _share, _place, [], _fresh?), do: :ok

  defp transfer(guest, share, place, paths, fresh?) do
    list = Enum.map(paths, &["./", &1, 0])

    # Into an empty place, nothing is there to replace: tar alone, which
    # busybox's does too (`-o`: owned by whoever unpacks, as GNU's).
    words =
      if fresh?,
        do: ["sh", "-c", ~s(mkdir -p -- "$1" && tar -x -o -f - -C "$1"), "mwt-sync", place],
        else: ["bash", "-c", @receive, "mwt-sync", place, @stage, @place_python]

    # The host's tar writes its own errors beside the list, in MWT's own
    # folder.
    with_file(list, fn file ->
      errors = file <> ".errors"
      words = guest.stream.(words)

      case run_status(
             ["-c", @send, "mwt-sync", share, file | words],
             [{"MWT_ERRORS", errors}],
             guest,
             @send_seconds
           ) do
        {:ok, _output} ->
          :ok

        {:error, @unread_status, _text} ->
          {:partial, errors |> head_of() |> String.trim() |> error_text()}

        {:error, _status, text} ->
          detail = errors |> head_of() |> String.trim() |> error_text()
          {:error, "The files couldn't be sent: " <> Enum.join([detail, text], " ")}
      end
    end)
  end

  @doc """
  Runs `words` in the VM behind `guest` and returns what it printed: data
  the VM writes, so at most `max` bytes of it are taken, and more is an
  error, the command stopped (`MWTClient.Sandbox.Bounded`). Its errors are
  the VM's too, apart from the data: the start of them is the error
  returned. The pull from the VM to this machine.
  """
  @spec read(map(), [String.t()], pos_integer()) :: {:ok, binary()} | {:error, String.t()}
  def read(guest, words, max) do
    [command | args] = guest.stream.(words)

    case Bounded.cmd(command, args, max: max, seconds: @seconds, env: guest.env) do
      {:ok, output, _errors, 0} -> {:ok, output}
      {:ok, _output, errors, _status} -> {:error, errors |> String.trim() |> error_text()}
      {:error, {:too_long, _head}} -> {:error, "it is more than #{max} bytes"}
      {:error, :timeout} -> {:error, "it took longer than #{@seconds} s"}
    end
  end

  @doc """
  Sends the folder `source` whole into `to` in the VM behind `guest`, a
  place that holds nothing yet: steps 1 and 4 of a look, for a folder sent
  once. Nothing is recorded.
  """
  @spec copy(Path.t(), map(), Path.t()) :: :ok | {:error, String.t()}
  def copy(source, guest, to) do
    with {:ok, scan} <- scan(source, System.os_time(:second), :mwt) do
      # Sent once, so it must arrive whole: a file tar couldn't read fails it.
      case transfer(guest, source, guest.place.(to), Enum.sort(Map.keys(scan.entries))) do
        {:partial, text} -> {:error, "The files couldn't be sent: " <> text}
        sent -> sent
      end
    else
      {:error, reason} -> {:error, explain(reason)}
    end
  end

  # A step whose output is a count or nothing: at most `@error_bytes` of it
  # are taken. Its errors are apart, so a warning in the VM doesn't spoil
  # the count.
  defp run(args, env, guest, seconds \\ @seconds) do
    case run_status(args, env, guest, seconds) do
      {:ok, output} -> {:ok, output}
      {:error, _status, text} -> {:error, text}
    end
  end

  # The same, with how it ended when it failed: its exit status, or
  # `:too_long` or `:timeout`.
  defp run_status(args, env, guest, seconds) do
    case Bounded.cmd("bash", args, max: @error_bytes, seconds: seconds, env: env ++ guest.env) do
      {:ok, output, _errors, 0} ->
        {:ok, output}

      {:ok, output, errors, status} ->
        {:error, status, output |> Bounded.failure(errors, @error_bytes) |> error_text()}

      {:error, {:too_long, head}} ->
        {:error, :too_long, "it printed more than 64 KiB: " <> error_text(head)}

      {:error, :timeout} ->
        {:error, :timeout, "it took longer than #{seconds} s"}
    end
  end

  # Text from the VM, or from tar here about files in it, as a status's
  # error: made to show all it holds, and short enough for a page.
  defp error_text(text), do: text |> Shown.text() |> Bounded.brief(@error_shown)

  # The start of a file of errors: what wrote it is done, but its length
  # is not MWT's to decide.
  defp head_of(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        try do
          case IO.binread(file, @error_bytes) do
            data when is_binary(data) -> data
            _eof_or_error -> ""
          end
        after
          File.close(file)
        end

      {:error, _reason} ->
        ""
    end
  end

  # A file holding `iodata`, in a folder only MWT's user can open: what a
  # command reads from it is what MWT wrote.
  defp with_file(iodata, fun) do
    Scratch.with_dir("mwt-sync", fn dir ->
      path = Path.join(dir, "list")
      File.write!(path, iodata)
      fun.(path)
    end)
  end

  # What the copy holds after a send: the folder as scanned, except a path
  # that changed while it was sent, which counts as unknown; and those
  # paths.
  defp after_send(share, scan, send, remove, have) do
    sent = Map.drop(have, remove) |> Map.merge(Map.take(scan.entries, send))
    moved = Enum.reject(send, &as_scanned?(share, &1, scan))
    {unknown(sent, moved), moved}
  end

  defp write_sent(dir, record, sent) do
    path = sent_file(dir, record.path)
    File.mkdir_p!(Path.dirname(path))
    temporary = "#{path}.#{System.unique_integer([:positive])}"

    File.write!(
      temporary,
      :erlang.term_to_binary(%{vm: record.vm, path: record.path, sent: sent}, [:compressed])
    )

    File.rename!(temporary, path)
  end

  defp done(record, scan, sent, checked_at, sent_count, removed) do
    now = DateTime.utc_now()
    changed? = sent_count + removed > 0
    unread = record.status |> Map.get(:unread, []) |> MapSet.new(& &1.path)

    status = %{
      record.status
      | files: scan.files,
        bytes: scan.bytes,
        synced_at: now,
        changed_at: if(changed?, do: now, else: record.status.changed_at),
        error: nil,
        sent: sent_count,
        removed: removed,
        # A file that can't be read is unknown too, but not being written:
        # it is tried at each sync, never one sync more.
        unsettled:
          MapSet.size(scan.unsettled) +
            Enum.count(sent, fn {path, entry} -> entry == :unknown and path not in unread end)
    }

    %{record | sent: sent, checked_at: checked_at, status: status}
  end

  @doc """
  The VM's file list as `@list` prints it, as entries by path. A record
  that isn't a plain relative path is left out. The list is the VM's: at
  most `most` records are read, and a list holding more is
  `{:error, :too_many}`. What is kept is copied out of `output`, so the
  list itself isn't held with it.
  """
  @spec parse_list(binary(), pos_integer()) :: {:ok, %{binary() => entry()}} | {:error, :too_many}
  def parse_list(output, most \\ @max_listed), do: parse_records(output, 0, most, %{})

  defp parse_records(output, at, left, have) do
    case fields(output, at, 5, []) do
      :done ->
        {:ok, have}

      {_record, _next} when left == 0 ->
        {:error, :too_many}

      {[kind, size, mtime, target, path], next} ->
        have =
          if relative?(path),
            do: Map.put(have, :binary.copy(path), listed(kind, size, mtime, target)),
            else: have

        parse_records(output, next, left - 1, have)
    end
  end

  # The next `count` fields from `at`, each ended by a NUL, or `:done` when
  # fewer are left.
  defp fields(_output, at, 0, acc), do: {Enum.reverse(acc), at}

  defp fields(output, at, count, acc) do
    case :binary.match(output, <<0>>, scope: {at, byte_size(output) - at}) do
      {nul, 1} -> fields(output, nul + 1, count - 1, [binary_part(output, at, nul - at) | acc])
      :nomatch -> :done
    end
  end

  defp listed("f", size, mtime, _target) do
    with {size, ""} <- Integer.parse(size),
         {seconds, _fraction} <- Integer.parse(mtime) do
      {:file, size, seconds}
    else
      _ -> :unknown
    end
  end

  defp listed("d", _size, _mtime, _target), do: :dir
  defp listed("l", _size, _mtime, target), do: {:link, :binary.copy(target)}
  defp listed(_other, _size, _mtime, _target), do: :unknown

  defp relative?(path) do
    path != "" and
      Enum.all?(:binary.split(path, "/", [:global]), &(&1 not in ["", ".", ".."]))
  end

  defp depth(path), do: length(:binary.split(path, "/", [:global]))

  @doc """
  The folder at `root` as this machine has it: its entries by relative
  path (working trees left out), the change times and inodes of its files,
  the files changed in the last 2 s before `now`, and the working trees it
  holds. For a share, `project?` when `root` is one itself, and an error
  when it is inside one; a folder of MWT's own is never either.
  """
  @spec scan(Path.t(), integer(), kind(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def scan(root, now, kind \\ :share, max_bytes \\ @max_bytes) do
    cond do
      not File.dir?(root) ->
        {:error, :missing}

      kind == :share and repository?(root) ->
        {:ok, %{project?: true, trees: [""]}}

      inside = kind == :share && enclosing(Path.dirname(root)) ->
        {:error, {:inside, inside}}

      true ->
        acc = %{
          kind: kind,
          project?: false,
          entries: %{},
          stamps: %{},
          unsettled: MapSet.new(),
          trees: [],
          files: 0,
          bytes: 0,
          count: 0,
          max_bytes: max_bytes
        }

        with {:ok, acc} <- walk([{"", root}], acc, now) do
          {:ok, acc |> Map.drop([:kind, :max_bytes]) |> Map.update!(:trees, &Enum.sort/1)}
        end
    end
  end

  defp walk([], acc, _now), do: {:ok, acc}

  defp walk([{rel, abs} | rest], acc, now) do
    case :file.list_dir_all(abs) do
      {:ok, names} ->
        Enum.reduce_while(names, {:ok, rest, acc}, fn name, {:ok, queue, acc} ->
          # A name in the system's encoding comes as characters, any other
          # as its raw bytes.
          name = if is_list(name), do: List.to_string(name), else: name
          child_rel = if rel == "", do: name, else: rel <> "/" <> name
          child = Path.join(abs, name)

          # The name a send stages under in the VM is never copied.
          if child_rel == @stage do
            {:cont, {:ok, queue, acc}}
          else
            case add(acc, child_rel, child, now) do
              {:dir, acc} -> {:cont, {:ok, [{child_rel, child} | queue], acc}}
              {:ok, acc} -> {:cont, {:ok, queue, acc}}
              {:error, _} = error -> {:halt, error}
            end
          end
        end)
        |> case do
          {:ok, queue, acc} -> walk(queue, acc, now)
          error -> error
        end

      {:error, _} ->
        # A folder that can't be read is left as it is: empty in the copy.
        walk(rest, acc, now)
    end
  end

  defp add(acc, rel, abs, now) do
    case File.lstat(abs, time: :posix) do
      {:ok, %File.Stat{type: :directory}} ->
        if acc.kind == :share and repository?(abs),
          do: {:ok, %{acc | trees: [rel | acc.trees]}},
          else: counted(%{acc | entries: Map.put(acc.entries, rel, :dir)}, :dir)

      {:ok, %File.Stat{type: :regular} = stat} ->
        acc = %{
          acc
          | entries: Map.put(acc.entries, rel, {:file, stat.size, stat.mtime}),
            stamps: Map.put(acc.stamps, rel, {stat.ctime, stat.inode}),
            unsettled:
              if(stat.mtime >= now - @settle_seconds or stat.ctime >= now - @settle_seconds,
                do: MapSet.put(acc.unsettled, rel),
                else: acc.unsettled
              ),
            files: acc.files + 1,
            bytes: acc.bytes + stat.size
        }

        counted(acc, :ok)

      {:ok, %File.Stat{type: :symlink}} ->
        case :file.read_link_all(abs) do
          {:ok, target} when is_binary(target) ->
            counted(%{acc | entries: Map.put(acc.entries, rel, {:link, target})}, :ok)

          {:ok, target} ->
            entry = {:link, IO.chardata_to_string(target)}
            counted(%{acc | entries: Map.put(acc.entries, rel, entry)}, :ok)

          {:error, _} ->
            {:ok, acc}
        end

      # Devices, sockets, pipes, and what vanished or can't be read.
      _other ->
        {:ok, acc}
    end
  end

  defp counted(acc, result) do
    acc = %{acc | count: acc.count + 1}

    cond do
      acc.count > @max_entries -> {:error, {:too_big, :entries}}
      acc.bytes > acc.max_bytes -> {:error, {:too_big, :bytes}}
      true -> {result, acc}
    end
  end

  # What a path is now, as `scan/4` records it, and a file's change time
  # and inode: read raw, past Erlang's file server, since a send asks it of
  # every file it sent.
  defp entry(path) do
    case :file.read_link_info(path, [:raw, {:time, :posix}]) do
      {:ok, info} ->
        case File.Stat.from_record(info) do
          %File.Stat{type: :regular} = stat ->
            {{:file, stat.size, stat.mtime}, {stat.ctime, stat.inode}}

          %File.Stat{type: :directory} ->
            {:dir, nil}

          %File.Stat{type: :symlink} ->
            {link(path), nil}

          _other ->
            {:unknown, nil}
        end

      {:error, _} ->
        {:unknown, nil}
    end
  end

  # Whether the path `path` of `share` is still what the scan found there:
  # a file of the same size and time, its change time and inode unmoved.
  defp as_scanned?(share, path, scan) do
    {entry, stamp} = entry(Path.join(share, path))
    entry == scan.entries[path] and (stamp == nil or stamp == scan.stamps[path])
  end

  defp link(path) do
    case :file.read_link_all(path) do
      {:ok, target} -> {:link, IO.chardata_to_string(target)}
      _ -> :unknown
    end
  end

  @doc """
  The git working tree holding `path`, the folder itself or one above it:
  the nearest folder with `.git`, as git looks for it. Nil when none.
  """
  @spec enclosing(Path.t()) :: Path.t() | nil
  def enclosing(path) do
    cond do
      repository?(path) -> path
      path == "/" -> nil
      true -> enclosing(Path.dirname(path))
    end
  end

  # A repository: a folder with a `.git` entry, its working tree, or a git
  # folder itself, as git tells one (`HEAD`, `objects/` and `refs/`): a bare
  # repository, a mirror, the target of `--separate-git-dir`. Either is left
  # out of the copy: a git folder holds its `config`, whose remote URLs can
  # carry a token, its hooks, and every object, uncommitted work stashed.
  defp repository?(dir),
    do: match?({:ok, _}, File.lstat(Path.join(dir, ".git"))) or git_folder?(dir)

  defp git_folder?(dir) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(dir, "HEAD"))) and
      match?({:ok, %File.Stat{type: :directory}}, File.lstat(Path.join(dir, "objects"))) and
      match?({:ok, %File.Stat{type: :directory}}, File.lstat(Path.join(dir, "refs")))
  end

  @doc """
  One sync of each folder in `records` (by path), one after the other, for
  the sandbox server's task, once the VM shows every share in `shares`
  and nothing else (`MWTClient.Sandbox.ShareMounts.arrange/2`). Returns the
  records after it and how long it took, in milliseconds. `opts` go to
  each `sync/4`, but `:progress`, which is called with the path too.
  """
  @spec sync_all(%{Path.t() => record()}, [Path.t()], map(), Path.t(), keyword()) :: %{
          records: %{Path.t() => record()},
          took: non_neg_integer()
        }
  def sync_all(records, shares, guest, dir, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    progress = Keyword.get(opts, :progress, fn _path, _phase -> :ok end)

    records =
      case ShareMounts.arrange(guest, shares) do
        :ok ->
          Map.new(records, fn {path, record} ->
            opts = Keyword.put(opts, :progress, &progress.(path, &1))

            try do
              {path, sync(record, guest, dir, opts)}
            rescue
              error -> {path, put_in(record.status.error, Exception.message(error))}
            end
          end)

        {:error, message} ->
          Map.new(records, fn {path, record} ->
            {path, %{record | checked_at: nil, status: %{record.status | error: message}}}
          end)
      end

    %{records: records, took: System.monotonic_time(:millisecond) - started}
  end

  @doc "What the pages compare to tell whether a record changed: its status but the time of the last look."
  @spec shown(record()) :: map()
  def shown(record), do: Map.delete(record.status, :synced_at)

  @doc "Why a folder couldn't be copied, in words; `max_bytes` is the most it could hold."
  @spec explain(term(), pos_integer()) :: String.t()
  def explain(reason, max_bytes \\ @max_bytes)
  def explain(:missing, _max_bytes), do: "The folder isn't there."

  def explain({:inside, root}, _max_bytes),
    do:
      "It is inside the git working tree #{root}, so nothing of it is copied: it would carry what that repository ignores. Share the repository instead."

  def explain({:too_big, :entries}, _max_bytes),
    do:
      "Outside its git repositories, it holds more than #{@max_entries} files and folders, so nothing of it is copied. Share a smaller folder."

  def explain({:too_big, :bytes}, max_bytes),
    do:
      "Outside its git repositories, it holds more than #{gib(max_bytes)} GiB, half the VM's work disk, so nothing of it is copied. Share a smaller folder, or give the work disk more room in Settings."

  defp gib(bytes), do: bytes |> div(1024 * 1024 * 1024) |> max(1)
end
