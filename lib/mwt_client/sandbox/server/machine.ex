defmodule MWTClient.Sandbox.Server.Machine do
  @moduledoc """
  The VM and its image, in the sandbox server's state: creating, starting,
  stopping and recreating the VM in its bubble, its disks and their copies,
  seeding its memory, building the image, and noticing what changed while
  nobody looked.

  The slow work (`msb`, podman, copying disks) runs in tasks; what is here
  starts them and takes their results. Runs in the server's process
  (`MWTClient.Sandbox.Server.State`).
  """

  require Logger

  alias MWTClient.LogFile.Redact

  alias MWTClient.Sandbox.{
    Bubble,
    Build,
    EventDetails,
    Disks,
    Grant,
    Guest,
    Image,
    ImageCheck,
    Inbox,
    Memory,
    MemoryControl,
    Monitor,
    Msb,
    NestedVirt,
    Projects,
    Settings,
    Sockets,
    VM,
    Workspace
  }

  alias MWTClient.Sandbox.Msb.Commands
  alias MWTClient.Sandbox.Server.{Copying, Forwarding, HostRuns, MemoryCopy, ShareSync, State}

  @build_log_limit 400
  # The VM actions that may start a VM.
  @starting [:start, :create]
  # What stopping takes at most on MWT's way out: the server's room to stop
  # (`MWTClient.Sandbox.Server.child_spec/1`), less saving its state first.
  @shut_down_ms 25_000
  # Where the VM's recorder (`priv/sandbox/mwt-recorder`) keeps each boot.
  @boots "/cache/mwt/boots"

  @doc """
  The launcher Zed's SSH config names; a failure only matters there. A
  missing runtime is shown in the UI already.
  """
  def write_launcher(username) do
    case Msb.write_launcher(username) do
      :ok ->
        :ok

      {:error, :no_runtime} ->
        :ok

      {:error, reason} ->
        Logger.warning("could not write the msb launcher: #{inspect(reason)}", system: :sandbox)
    end
  end

  @doc """
  What is missing on this machine for a VM to run, in words for the user.
  """
  def needs do
    bubble =
      case Bubble.available() do
        :ok -> []
        {:error, message} -> [message]
      end

    relay = if Bubble.relay(), do: [], else: ["MWT's relay is missing from this build."]

    disks =
      case Disks.missing_tools() do
        [] -> []
        tools -> ["#{Enum.join(tools, ", ")} not found (package e2fsprogs)."]
      end

    bubble ++ relay ++ disks
  end

  @doc """
  Starts one of the VM's actions (start, stop, a copy of Home and the like) in a task, with `busy` as what the pages show meanwhile.
  """
  def vm_task(state, action, busy) do
    # Taken while the VM is still free: the stop's own copy of its memory.
    memory_copy = if action == :stop, do: MemoryCopy.copy_job(state)
    state = state |> State.write_inbox() |> State.change(:vm, &%{&1.vm | busy: busy, error: nil})

    # A VM made before MWT kept records gets one now, for its boot to write.
    state =
      if action == :start and is_nil(State.vm_record(state)),
        do: State.changed(Map.put(state, :vm_record, record(nil, state.created_ref, false))),
        else: state

    record = State.vm_record(state)
    name = state.vm.name
    username = state.username
    folders = state.folders
    sizes = disk_sizes(state.settings)
    bubble = bubble_spec(state, record)
    grants = state.grants
    job = boot_job(state, record, :keep)
    memory_gib = state.settings.memory_gib
    server = self()

    work =
      case action do
        :start ->
          fn ->
            :ok = Copying.drain(server)

            with :ok <- prepare(folders, sizes, bubble),
                 # Best effort: a VM that keeps an old export still starts.
                 # It is logged, and only costs public downloads their
                 # anonymity until the next start.
                 _cleared <- clear_legacy_env(username, name, grants),
                 {:ok, _} <- MemoryControl.prepare(username, name, memory_gib),
                 {:ok, output} <- Bubble.start(bubble, Commands.start(name), 120) do
              {:ok, output, boot(job)}
            end
          end

        :stop ->
          fn ->
            # The memory as it is at the last moment, here before it goes.
            _copied = MemoryCopy.run(memory_copy)

            with {:ok, _output} = stopped <- Bubble.stop(username),
                 :ok <- Copying.drain(server),
                 do: stopped
          end
      end

    State.task(state, {:vm, action}, work)
  end

  @doc """
  On MWT's way out, locked or quit (never after a crash, which leaves the
  VM to the restarted server): a VM action under way that may start the VM
  (a start, a create or recreate) is ended, and the VM is stopped, by
  `within_ms`. Its status may still read `:stopped` while one runs, and a
  first create has no VM yet, so neither is asked: what an action ended
  halfway had launched is stopped too (`Bubble.stop_by/3`). Returns the
  actions ended.

  Ending an action kills its task at once, wherever it is: a tool it waits
  on (a copy of Home, `mkfs.ext4`, `resize2fs`) runs on to its own end
  without it. The VM then never starts on it, and the next start finds the
  disk as that tool left it.
  """
  def shut_down(state, within_ms \\ @shut_down_ms) do
    deadline = System.monotonic_time(:millisecond) + within_ms
    ended = end_actions(state)

    if ended != [] or state.vm.exists? do
      case Bubble.stop_by(state.username, state.vm.name, deadline) do
        :ok ->
          :ok

        {:error, message} ->
          Logger.warning("stopping the VM as MWT closes failed: #{message}", system: :sandbox)
      end
    end

    ended
  end

  # Each start or create under way, its task killed, once it has ended.
  defp end_actions(state) do
    for {ref, {:vm, action}} <- state.tasks,
        action in @starting,
        pid = State.task_pid(state, ref),
        is_pid(pid) do
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      after
        1_000 -> :ok
      end

      action
    end
  end

  @doc """
  Gives the host back the space the VM's disks hold for what it deleted
  (`Disks.reclaim!/1`), in a task, with the VM stopped and busy meanwhile.
  """
  def reclaim(state) do
    folders = state.folders
    server = self()

    work = fn ->
      :ok = Copying.drain(server)

      try do
        results =
          for name <- Disks.names(),
              path = Map.fetch!(folders, name),
              File.regular?(path),
              do: {name, Disks.reclaim!(path)}

        {:ok, results}
      rescue
        error -> {:error, Exception.message(error)}
      end
    end

    state
    |> State.change(:vm, &%{&1.vm | busy: "Reclaiming disk space…", error: nil})
    |> State.task({:vm, :reclaim}, work)
  end

  @create_defaults %{home: :keep, cache: :keep, memory: :keep}

  @doc """
  Creating (or recreating) the VM: stop it, snapshot Home, apply what you
  chose for Home, Cache and the VM's memory, prepare the folders, then
  `msb create --replace`. All of it in a task, with the VM stopped.
  """
  def create(state, options, busy) do
    options = Map.merge(@create_defaults, options || %{})

    with :ok <- check_options(state, options) do
      memory_copy = MemoryCopy.copy_job(state)
      load = load_again(state)
      busy = if load, do: "#{busy} (loading the image into this MWT's msb first)", else: busy

      state =
        state |> State.write_inbox() |> State.change(:vm, &%{&1.vm | busy: busy, error: nil})

      spec = vm_spec(state)
      args = Commands.create(Map.put(spec, :env, []))

      record = record(State.now(), state.image.tag, true)

      job = %{
        server: self(),
        username: state.username,
        name: state.vm.name,
        existed?: state.vm.exists?,
        folders: state.folders,
        sizes: disk_sizes(state.settings),
        bubble: bubble_spec(state, record),
        snapshots: state.snapshots,
        snapshot_tag: tag_of(state.created_ref),
        ref: state.image.tag,
        record: record,
        boot: boot_job(state, record, options.memory),
        memory_copy: memory_copy,
        spec: :erlang.phash2(spec),
        args: args,
        options: options,
        load: load
      }

      # The VM's servers stop being forwarded with it, and the VM made again
      # gets a tunnel of its own once it runs (`Forwarding.sync/1`).
      state = state |> State.task({:vm, :create}, fn -> run_create(job) end) |> Forwarding.sync()
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp check_options(state, options) do
    cond do
      options.home not in [:keep, :empty] and
          not match?({:snapshot, id} when is_binary(id), options.home) ->
        {:error, :bad_options}

      match?({:snapshot, _}, options.home) and
          not Enum.any?(state.snapshots, &({:snapshot, &1.id} == options.home)) ->
        {:error, :no_snapshot}

      options.cache not in [:keep, :clear] ->
        {:error, :bad_options}

      options.memory not in [:keep, :mine, :empty] ->
        {:error, :bad_options}

      options.memory == :mine and not Memory.host_memory?() ->
        {:error, :no_memory}

      # microsandbox would make the VM and then refuse to boot it.
      state.settings.nested_virt and NestedVirt.host() != :allowed ->
        {:error, {:no_nested_virt, NestedVirt.host()}}

      true ->
        :ok
    end
  end

  @doc """
  What to load again before the VM is created: the current image, when the
  msb that loaded it (`Build.loaded_by`) isn't `runtime`, this MWT's. Nil
  when it is, or when the image is no build of MWT's.
  """
  @spec load_again(map(), String.t() | nil) ::
          %{ref: String.t(), dir: Path.t(), runtime: String.t() | nil} | nil
  def load_again(state, runtime \\ Msb.runtime_version()) do
    case Enum.find(state.builds, &(&1.ref == state.image.tag)) do
      %Build{loaded_by: ^runtime} -> nil
      %Build{ref: ref} -> %{ref: ref, dir: build_dir(state), runtime: runtime}
      nil -> nil
    end
  end

  defp run_create(job) do
    # The memory as it is at the last moment, here before the VM goes.
    _copied = MemoryCopy.run(job.memory_copy)
    # A clean stop first: the disks are copied and changed below, and a disk
    # the VM still writes must not be.
    {:ok, _} = Bubble.stop(job.username)
    # Copy commands address the VM by its reused name. None of the old
    # tasks may still issue one when the replacement starts.
    :ok = Copying.drain(job.server)

    # Before anything of the VM's changes: an image that can't be loaded
    # leaves its disks and Home as they were.
    loaded = if job.load, do: Image.load(job.username, job.load.dir, job.load.ref), else: :ok

    case loaded do
      :ok ->
        job |> create_stopped() |> Map.put(:loaded, job.load)

      {:error, _message} = error ->
        %{
          result: error,
          spec: job.spec,
          ref: job.ref,
          record: job.record,
          snapshots: job.snapshots,
          taken: nil,
          booted: nil,
          options: job.options,
          loaded: nil
        }
    end
  end

  defp create_stopped(job) do
    Disks.ensure!(job.folders, job.sizes)

    # Home is copied before anything changes it, so emptying it or going back
    # to an older snapshot can be undone.
    {snapshots, taken} =
      if job.existed? do
        snapshot = Disks.snapshot!(job.folders, job.snapshot_tag, State.now())
        {[snapshot | job.snapshots], snapshot}
      else
        {job.snapshots, nil}
      end

    outcome =
      try do
        case job.options.home do
          :keep -> :ok
          :empty -> Disks.empty!(job.folders.home)
          {:snapshot, id} -> Disks.restore!(job.folders, Enum.find(snapshots, &(&1.id == id)))
        end

        if job.options.cache == :clear, do: Disks.empty!(job.folders.cache)

        with :ok <- prepare(job.folders, job.sizes, job.bubble),
             {:ok, output} <- Bubble.start(job.bubble, job.args, 300) do
          {{:ok, output}, boot(job.boot)}
        else
          error -> {error, nil}
        end
      rescue
        error -> {{:error, Exception.message(error)}, nil}
      end

    {kept, removed} = Disks.keep(snapshots, kept_count(job.username, "vm_snapshots"))
    Enum.each(removed, &Disks.delete!(job.folders, &1))
    {result, booted} = outcome

    %{
      result: result,
      spec: job.spec,
      ref: job.ref,
      record: job.record,
      snapshots: kept,
      taken: taken,
      booted: booted,
      options: job.options
    }
  end

  # Before every start: the disks exist, at least as big as the settings
  # say, and so do the folders a VM made before 2026-11-16 mounts. The VM is
  # stopped meanwhile. MWT writes nothing into any of them.
  defp prepare(folders, sizes, bubble) do
    Disks.ensure!(folders, sizes)
    if legacy = bubble[:legacy], do: Enum.each([legacy.inbox, legacy.optmem], &File.mkdir_p!/1)
    :ok
  rescue
    error -> {:error, "Preparing the VM's disks failed: " <> Exception.message(error)}
  end

  # Which VM this is, for the boot script to write into it: a new id each
  # time MWT creates one. `copied` for one made since 2026-11-16, with
  # nothing of this machine mounted.
  defp record(created_at, image, copied) do
    %{
      id: :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower),
      created_at: created_at,
      image: image,
      copied: copied
    }
  end

  # `memory`: what the VM's memory takes at this boot (`Memory.at_boot/4`).
  defp boot_job(state, record, memory) do
    %{
      username: state.username,
      name: state.vm.name,
      record: record,
      inbox: State.inbox_dir(state),
      dir: state.dir,
      optmem: state.folders.optmem,
      optmem?: Settings.optmem?(state.settings),
      memory_gib: state.settings.memory_gib,
      memory: memory
    }
  end

  # After every boot, in the VM: its RAM let grow to what the settings say
  # (it boots with `MemoryControl.minimum/1`); then, before anything there
  # reads them, MWT's files at /mnt/mwt, the memory a VM made before
  # 2026-11-16 kept here, a copy of yours or none when you asked, else
  # MWT's copy when the VM has none and OptMem is on; then the boot script, which copies for itself what MWT has for it (the agents'
  # instructions, the memo tool). A VM whose RAM didn't grow, or whose image
  # can't run the script, still runs and gets the rest; the same text is at
  # /mnt/mwt/AGENTS.md. What went wrong is in the result, for the page.
  defp boot(job) do
    resized = Bubble.resize_memory(job.username, job.memory_gib * 1024)

    inbox =
      Inbox.record(job.inbox, job.record.id)
      |> Inbox.into_vm(job.username, job.name, job.dir, fresh: true)

    guest = Guest.vm(job.username, job.name)
    moved = Memory.move_in(guest, job.optmem)
    root = with({:ok, root} <- Workspace.locate(job.username), do: root, else: (_none -> nil))
    memory = Memory.at_boot(guest, root, job.memory, job.optmem?)

    created = if job.record.created_at, do: DateTime.to_iso8601(job.record.created_at), else: ""
    args = [job.record.id, created, job.record.image || "", job.name]

    script =
      Msb.run(job.username, Commands.exec(job.name, ["/mnt/mwt/bin/mwt-boot" | args]), 60)

    %{
      resized: resized,
      inbox: inbox,
      moved: moved,
      seed: memory.seed,
      emptied: memory.emptied,
      restored: memory.restored,
      script: script
    }
  end

  # What a boot did, into the state: the copy of /mnt/mwt the sync goes on
  # from, the memory, and what failed, as the VM's error.
  defp booted(state, nil), do: state

  defp booted(state, booted) do
    state = %{state | inbox_sync: booted.inbox, inbox_due: false}

    state =
      case booted.moved do
        :moved ->
          State.log(state, %{outcome: :vm, summary: "The VM's memory moved onto its own disk"})

        _ ->
          state
      end

    state =
      case booted.seed do
        {:ok, count} -> seeded(state, count)
        _ -> state
      end

    state =
      case Map.get(booted, :emptied) do
        {:ok, aside} ->
          # The copy starts over: every file the VM has is compared again.
          state
          |> State.change(:memory_copy, &(&1.memory_copy && %{&1.memory_copy | brought: %{}}))
          |> State.log(%{
            outcome: :vm,
            summary:
              "The VM's memory started empty: what it remembered is set aside in the VM" <>
                if(aside, do: ", and MWT's copy in #{aside}", else: "")
          })

        _ ->
          state
      end

    state =
      case Map.get(booted, :restored, :none) do
        {:ok, count} ->
          State.log(state, %{
            outcome: :vm,
            summary:
              "The VM's memory came back from MWT's copy on this machine (#{count} memories)"
          })

        _ ->
          state
      end

    errors =
      [
        resize_error(booted.resized),
        booted.inbox.status.error &&
          "MWT's files couldn't be put in the VM at /mnt/mwt: " <> booted.inbox.status.error,
        match?({:error, _}, booted.moved) && elem(booted.moved, 1),
        match?({:error, _}, booted.seed) && elem(booted.seed, 1),
        match?({:error, _}, Map.get(booted, :emptied)) && elem(booted.emptied, 1),
        match?({:error, _}, Map.get(booted, :restored)) && elem(booted.restored, 1),
        script_error(booted.script)
      ]
      |> Enum.filter(&is_binary/1)

    # A first copy of its memory as soon as it runs (`MemoryCopy`).
    state = state |> Copying.answer_waiters() |> check_image() |> MemoryCopy.start()

    # Some come from the VM's own boot script: on one line, cut short.
    Enum.each(errors, &Logger.warning("VM boot step failed: #{Redact.scrub(&1)}"))

    if errors == [],
      do: state,
      else: State.change(state, :vm, &%{&1.vm | error: Enum.join(errors, " ")})
  end

  # It booted with less (`MemoryControl.minimum/1`); the monitor may still
  # grow it later, as it does when the VM needs more.
  defp resize_error({:error, message}),
    do: "Growing the VM's RAM to what the settings give it failed, so it has less: " <> message

  defp resize_error(_resized), do: nil

  # Its lines `mwt-boot: ...` say each step it couldn't take; it takes the
  # others still, unless msb's deadline cut it short.
  defp script_error({:error, message}),
    do: "The VM's boot script failed: " <> String.slice(message, 0, 2_000)

  defp script_error(_ran), do: nil

  # Each VM's image is checked once, after its first start
  # (`MWTClient.Sandbox.ImageCheck`), in a task of its own: the VM is in use
  # meanwhile. A check MWT stopped halfway runs at the next start.
  defp check_image(state) do
    record = State.vm_record(state)
    checking? = Enum.any?(Map.values(state.tasks), &match?({:image_check, _id}, &1))

    with %{id: id} <- record,
         nil <- Map.get(record, :image_check),
         false <- checking?,
         {:ok, guest} <- Projects.guest(state.username, state.vm) do
      State.task(state, {:image_check, id}, fn -> ImageCheck.run(guest) end)
    else
      _other -> state
    end
  end

  defp image_check_summary(:intact), do: "The VM's image checked: every file as built"

  defp image_check_summary({:damaged, _files, count}),
    do:
      "The VM's image is damaged: #{if count == 0, do: "its checksum list", else: "#{count} files"}"

  defp image_check_summary(_unchecked), do: "The VM's image wasn't checked"

  # Every boot syncs every share, comparing each copy whole.
  defp reset_sync(state), do: ShareSync.reset(state)

  defp disk_sizes(settings),
    do: %{
      home: settings.home_gib,
      cache: settings.cache_gib,
      work: settings.work_gib,
      memory: Disks.memory_gib()
    }

  # A VM made before 2026-11-16 mounts MWT's files and its memory from
  # folders here: its bubble has them until it is recreated.
  defp bubble_spec(state, record) do
    legacy =
      if not Map.get(record || %{}, :copied, false),
        do: %{inbox: State.inbox_dir(state), optmem: state.folders.optmem}

    %{
      username: state.username,
      name: state.vm.name,
      disks: state.folders.dir,
      memory_gib: state.settings.memory_gib,
      legacy: legacy
    }
  end

  # What the VM is created with. Changing any of it means recreating the VM;
  # the disks' sizes are not here, since a disk grows at the next start.
  defp vm_spec(state) do
    spec = %{
      name: state.vm.name,
      image: state.image.tag,
      shell: "/bin/bash",
      cpus: state.settings.cpus,
      memory_gib: state.settings.memory_gib,
      disk_gib: state.settings.disk_gib,
      # Nothing of this machine is mounted: shared folders and /mnt/mwt are
      # copied in while it runs, so they aren't part of what it is made of,
      # and its memory is a disk. A VM made with folders mounted is stale
      # until recreated (2026-11-16).
      mounts: :none
    }

    # Only when on, so a VM made before the setting existed keeps the spec it
    # was made with and isn't taken for stale.
    if state.settings.nested_virt, do: Map.put(spec, :nested_virt, true), else: spec
  end

  defp tag_of(nil), do: nil

  defp tag_of(ref) do
    case String.split(ref, ":", parts: 2) do
      [_name, tag] -> tag
      [ref] -> ref
    end
  end

  @doc """
  Whether the VM was created from other settings than the ones you have now.
  """
  def stale?(%{vm: %VM{exists?: false}}), do: false

  def stale?(state),
    do: not is_nil(state.created_spec) and state.created_spec != :erlang.phash2(vm_spec(state))

  @doc """
  Asks microsandbox and the relay how the VM and the image are, in a task.
  """
  def check(state, options \\ []) do
    username = state.username
    name = state.vm.name
    tag = state.image.tag
    grants = state.grants

    State.task(state, :check, fn ->
      status = vm_status(username, name)

      cleanup =
        if Keyword.get(options, :clear_legacy_env, false) and match?({:ok, _}, status),
          do: clear_legacy_env(username, name, grants),
          else: :ok

      %{status: status, image?: Msb.image?(username, tag), env_cleanup: cleanup}
    end)
  end

  # Whether the VM runs is its relay's to say; whether it exists at all,
  # microsandbox's records.
  defp vm_status(username, name) do
    case Bubble.status(username) do
      :down ->
        case Msb.status(username, name) do
          :exists -> {:ok, :stopped}
          other -> other
        end

      up ->
        {:ok, up}
    end
  end

  # The image a create loaded again is this runtime's now, whether or not
  # the VM came up.
  defp loaded_again(state, nil), do: state

  defp loaded_again(state, %{ref: ref, runtime: runtime}) do
    state
    |> State.change(:builds, fn state ->
      Enum.map(state.builds, &if(&1.ref == ref, do: %{&1 | loaded_by: runtime}, else: &1))
    end)
    |> State.log(%{
      outcome: :vm,
      summary: "Image #{ref} loaded again, into msb #{runtime}",
      details: [
        EventDetails.section("Why", [
          {"Image", ref},
          {"Loaded into", "msb #{runtime}"},
          {"Because",
           "another msb had loaded it, and microsandbox 0.8 doesn't serve an image 0.7 loaded"}
        ])
      ]
    })
  end

  # What a check found that MWT didn't do: the VM stopped by itself (or
  # found running when this process started), or msb failing to say, once
  # per message.
  defp log_checked(was, vm) do
    cond do
      stopped_by_itself?(was, vm) ->
        ran = was.started_at && DateTime.diff(State.now(), was.started_at, :second)
        Logger.warning("VM #{vm.name} stopped without MWT stopping it, after #{ran} s")

      was.status != :running and vm.status == :running and is_nil(was.busy) ->
        Logger.info("VM #{vm.name} found running: MWT takes it back")

      vm.error != was.error and is_binary(vm.error) ->
        Logger.warning("VM #{vm.name} check: #{Redact.scrub(vm.error)}")

      true ->
        :ok
    end
  end

  defp stopped_by_itself?(was, vm),
    do: was.status == :running and vm.status != :running and is_nil(was.busy)

  # A VM that stopped without MWT stopping it: a crash, its kernel's panic
  # or its process ended here. Nothing in the VM outlives it but its disks,
  # so the event says what MWT saw of its last minutes, while the monitor
  # still has them, and where the rest of its record is.
  defp log_stopped_by_itself(state) do
    ran = state.vm.started_at && DateTime.diff(State.now(), state.vm.started_at, :second)
    monitor = Monitor.snapshot(state.username)

    State.log(state, %{
      outcome: :vm,
      summary:
        "The VM stopped without MWT stopping it" <>
          if(ran, do: ", after #{EventDetails.duration(ran)}", else: ""),
      details:
        EventDetails.safely("a VM that stopped by itself", fn ->
          [
            vm_details(state, [
              {"Ran for", ran && EventDetails.duration(ran)},
              {"Found stopped at", Calendar.strftime(State.now(), "%Y-%m-%d %H:%M:%S UTC")}
            ]),
            EventDetails.section("Where its record is", [
              {"In the VM",
               "#{@boots}: a folder per boot, the newest before the next boot's for this one: " <>
                 "the kernel's messages, and every 5 s the VM's memory and the processes " <>
                 "holding the most of it"},
              {"On this machine",
               "#{Sockets.host_dir(state.username)}, once the VM starts again: bubble.log.1 " <>
                 "(the relay's and msb's output) and console.log.1 (what the VM's kernel " <>
                 "printed on its console, a panic's last words included). The two runs " <>
                 "before are .2 and .3."},
              {"msb's own logs of the VM",
               Path.join([Msb.store(state.username), "sandboxes", state.vm.name, "logs"])}
            ])
            | Monitor.crash_details(monitor)
          ]
        end)
    })
  end

  @doc """
  Takes the result of a task that `vm_task/3`, `create/3`, `sync_memory_task/2` or `check/1` started.
  """
  def finished(state, :check, %{status: status, image?: image?} = result) do
    vm =
      case status do
        {:ok, status} -> %{state.vm | exists?: true, status: status}
        :missing -> %{state.vm | exists?: false, status: :stopped}
        {:error, message} -> %{state.vm | error: message}
      end

    vm =
      if vm.status == :running and is_nil(state.vm.started_at),
        do: %{vm | started_at: State.now()},
        else: vm

    vm = if vm.status != :running, do: %{vm | started_at: nil}, else: vm

    vm =
      case result[:env_cleanup] do
        {:error, message} -> %{vm | error: "Removing old credential exports failed: #{message}"}
        _ -> vm
      end

    state =
      if vm.status == :running and state.vm.status != :running,
        do: reset_sync(state),
        else: state

    state = if stopped_by_itself?(state.vm, vm), do: log_stopped_by_itself(state), else: state
    log_checked(state.vm, vm)

    state
    |> State.change(:vm, fn _ -> vm end)
    |> State.change(:image, fn state ->
      if state.image.building?, do: state.image, else: %{state.image | loaded?: image?}
    end)
  end

  def finished(state, :check, _crashed), do: state

  def finished(state, {:vm, :create}, %{} = done) do
    state =
      state
      |> loaded_again(Map.get(done, :loaded))
      |> State.change(:snapshots, fn _ -> done.snapshots end)
      |> State.changed()

    state =
      if done.taken,
        do:
          State.log(state, %{
            outcome: :vm,
            summary: "Home copied before recreating (#{done.taken.id})",
            details: [
              EventDetails.section("The copy", [
                {"Copy", done.taken.id},
                {"Image it ran", Map.get(done.taken, :tag)}
              ])
            ]
          }),
        else: state

    case done.result do
      {:ok, _output} ->
        state
        |> reset_sync()
        |> Map.merge(%{created_spec: done.spec, created_ref: done.ref, vm_record: done.record})
        |> State.change(
          :vm,
          &%{
            &1.vm
            | busy: nil,
              exists?: true,
              status: :running,
              started_at: State.now(),
              error: nil
          }
        )
        |> State.log(%{
          outcome: :vm,
          summary: "VM created from #{done.ref} and started#{create_words(done.options)}",
          details: [
            EventDetails.section("How it was made", [
              {"Image", done.ref},
              {"Home", home_words(done.options.home)},
              {"Cache", if(done.options.cache == :clear, do: "cleared", else: "kept")},
              {"Memory", memory_words(done.options.memory)}
            ]),
            vm_details(state)
          ]
        })
        |> booted(done.booted)
        |> State.changed()

      error ->
        finished(state, {:vm, :create_failed}, error)
    end
  end

  def finished(state, :memory_copy, result), do: MemoryCopy.finished(state, result)

  def finished(state, {:vm, :start}, {:ok, _output, booted}) do
    state
    |> reset_sync()
    |> State.change(
      :vm,
      &%{&1.vm | busy: nil, status: :running, started_at: State.now(), error: nil}
    )
    |> State.log(%{outcome: :vm, summary: "VM started", details: [vm_details(state)]})
    |> booted(booted)
  end

  def finished(state, {:vm, :stop}, {:ok, _output}) do
    %{state | inbox_sync: nil}
    |> State.change(:vm, &%{&1.vm | busy: nil, status: :stopped, started_at: nil, error: nil})
    |> State.log(%{
      outcome: :vm,
      summary: "VM stopped",
      details: [
        vm_details(state, [
          {"Ran for",
           state.vm.started_at &&
             EventDetails.duration(DateTime.diff(State.now(), state.vm.started_at, :second))}
        ])
      ]
    })
    |> Copying.answer_waiters()
  end

  def finished(state, {:vm, :reclaim}, {:ok, results}) do
    freed = results |> Enum.map(fn {_disk, r} -> max(r.before - r.after, 0) end) |> Enum.sum()

    state
    |> State.change(:vm, &%{&1.vm | busy: nil, error: nil, reclaimed: results})
    |> State.log(%{
      outcome: :vm,
      summary: "Disk space reclaimed: #{div(freed, 1_048_576)} MB freed",
      details: [
        EventDetails.section("Each disk", [
          {"Disks",
           {:list,
            Enum.map(results, fn {disk, r} ->
              "#{disk}: #{div(r.before, 1_048_576)} MB → #{div(r.after, 1_048_576)} MB"
            end)}}
        ])
      ]
    })
  end

  def finished(state, {:vm, action}, result) do
    message =
      case result do
        {:error, message} -> message
        other -> inspect(other)
      end

    state
    |> State.change(:vm, &%{&1.vm | busy: nil, error: message})
    |> State.log(%{
      outcome: :vm,
      summary: "msb #{action} failed: #{String.slice(message, 0, 200)}",
      details: [
        EventDetails.section("What failed", [
          {"Action", to_string(action)},
          {"Error", {:code, message}}
        ]),
        vm_details(state)
      ]
    })
    |> check()
  end

  # `key` is the grant's id, or `{id, host}` for one minted per host
  # (`Values.mint_key/2`). A value is kept until it stops being fresh, and
  # the ID token the mint printed beside it, if any, as long: one never
  # outlives the other.
  #
  # A mint that began before an edit changed how the grant makes its value
  # (or before the grant went) keeps nothing, and those waiting for it get
  # no value: what the old command printed never goes out once you changed
  # it. The cost: the requests that waited on it fail once, and the next
  # one mints the new way.
  def finished(state, {:mint, key}, result) do
    {continuations, minting} = Map.pop(state.minting, key, [])
    {made, mint_made} = Map.pop(Map.get(state, :mint_made, %{}), key)

    state = %{state | minting: minting} |> Map.put(:mint_made, mint_made)
    result = if made != nil and made != how_made_now(state, key), do: :stale, else: result

    {state, result} =
      case result do
        :stale ->
          {state, {:error, :no_value}}

        {:ok, %{value: value, id_token: id_token}, fresh_ms} ->
          until = System.monotonic_time(:millisecond) + fresh_ms

          id_tokens = Map.get(state, :id_tokens, %{})

          id_tokens =
            if id_token,
              do: Map.put(id_tokens, key, {id_token, until}),
              else: Map.delete(id_tokens, key)

          state =
            state
            |> Map.put(:minted, Map.put(state.minted, key, {value, until}))
            |> Map.put(:id_tokens, id_tokens)

          {state, {:ok, value}}

        other ->
          {state, other}
      end

    Enum.reduce(continuations, state, fn k, acc -> k.(acc, result) end)
  end

  def finished(state, {:endpoint, _from, _grant_id, _request} = purpose, result),
    do: MWTClient.Sandbox.Server.Values.answered(state, purpose, result)

  def finished(state, {:command, approval_id}, %{} = result),
    do: HostRuns.finished_command(state, approval_id, result)

  def finished(state, {:command, approval_id}, {:error, message}),
    do: HostRuns.finished_command(state, approval_id, %{error: message})

  def finished(state, :probe_host, tools) when is_list(tools) do
    state
    |> State.change(:host, &%{&1.host | tools: tools, probed_at: State.now(), probing?: false})
    |> State.write_host()
  end

  def finished(state, :probe_host, _crashed),
    do: State.change(state, :host, &%{&1.host | probing?: false})

  # A task from before credential scoping may finish during a dev reload.
  def finished(state, :env, _result), do: state

  # The mirror task tells the server what it did as it goes.
  def finished(state, :mirror, _result), do: state

  def finished(state, :sync, %{records: _records} = result), do: ShareSync.finished(state, result)

  def finished(state, :sync_inbox, result), do: Copying.finished(state, result)

  def finished(state, :sync, {:error, message}) do
    Logger.warning("copying the shared folders failed: #{message}", system: :sandbox)
    ShareSync.finished(state, {:error, message})
  end

  def finished(state, :delete_builds, _result), do: state

  # Kept on the VM it is about; a VM recreated meanwhile is checked anew.
  def finished(state, {:image_check, id}, result) do
    result = with {:error, why} <- result, do: {:failed, why}

    case State.vm_record(state) do
      %{id: ^id} = record ->
        state
        |> Map.put(:vm_record, Map.put(record, :image_check, %{result: result, at: State.now()}))
        |> State.log(%{
          outcome: :vm,
          summary: image_check_summary(result),
          details: [
            EventDetails.section("The image check", [
              {"Image", Map.get(record, :image)},
              {"Found", ImageCheck.explain(result)}
            ])
          ]
        })
        |> State.changed()

      _other ->
        state
    end
  end

  # How the grant `key` names makes its value now, nil once it is gone.
  defp how_made_now(state, key) do
    id = with {id, _host} <- key, do: id

    case Enum.find(state.grants, &(&1.kind == :token and Grant.credential_id(&1) == id)) do
      nil -> nil
      grant -> Grant.how_made(grant)
    end
  end

  defp seeded(state, nil), do: state

  defp seeded(state, count) do
    State.log(state, %{
      outcome: :vm,
      summary: "The VM's memory now starts from yours (#{count} memories)",
      details: [EventDetails.section("Memory", [{"Copied from yours", "#{count} memories"}])]
    })
  end

  @doc """
  The VM as it is set, for an event about it (`MWTClient.Sandbox.EventDetails`):
  its name, the image it was made from, what it may use; `rows` after them.
  """
  def vm_details(state, rows \\ []) do
    settings = state.settings

    EventDetails.section(
      "The VM",
      [
        {"Name", state.vm.name},
        {"Made from", state.created_ref},
        {"CPUs", settings.cpus},
        {"Memory", "#{settings.memory_gib} GiB"},
        {"Disks",
         "root #{settings.disk_gib} GiB, Home #{settings.home_gib} GiB, " <>
           "Cache #{settings.cache_gib} GiB, Work #{settings.work_gib} GiB"},
        {"VMs inside", settings.nested_virt && "on"}
      ] ++ rows
    )
  end

  defp memory_words(:mine), do: "copied from yours"
  defp memory_words(:empty), do: "started empty"
  defp memory_words(_kept), do: "kept"

  defp home_words(:empty), do: "emptied"
  defp home_words({:snapshot, id}), do: "from the copy #{id}"
  defp home_words(_kept), do: "kept"

  defp create_words(options) do
    words =
      Enum.reject(
        [
          options.home == :empty && "Home emptied",
          match?({:snapshot, _}, options.home) && "Home from a snapshot",
          options.cache == :clear && "Cache cleared",
          options.memory == :mine && "memory copied from yours",
          options.memory == :empty && "memory started empty"
        ],
        &(&1 == false)
      )

    if words == [], do: "", else: " · " <> Enum.join(words, ", ")
  end

  @doc """
  Removes the credential exports older MWT versions put in the VM's saved
  environment. Existing processes keep their environment until reconnected;
  no process is killed and the VM doesn't need recreation.
  """
  def clear_legacy_env(username, name, grants) do
    keys =
      grants
      |> Inbox.env()
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()

    case keys do
      [] ->
        :ok

      _ ->
        # The runtime cannot update exec defaults live. Persist this for
        # the next boot without stopping a user's running VM.
        case Msb.run(username, Commands.remove_env(name, keys), 30) do
          {:ok, _} ->
            :ok

          {:error, message} = error ->
            Logger.warning("could not remove legacy VM credential exports: #{message}",
              system: :sandbox
            )

            error
        end
    end
  end

  @doc """
  Where the image is built.
  """
  def build_dir(state), do: Path.join(state.dir, "build")

  @doc """
  Starts building the image, in a task that sends podman's output line by
  line: MWT's base, your layer and MWT's final layer (`Image.full/1`).
  `cache: false` builds every step again (`Image.build_script/3`).
  """
  def start_build(state, opts \\ []) do
    dir = build_dir(state)
    name = state.settings.image_name
    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()
    tag = Image.next_tag(name, today, state.builds)
    ref = "#{name}:#{tag}"
    layer = state.settings.image_layer
    full = Image.full(layer)
    Image.write_context(dir, full)

    building = %{
      name: name,
      tag: tag,
      layer: layer,
      containerfile: full,
      built_at: State.now()
    }

    # The image is loaded by the confined msb, which must be written.
    _ = Msb.write_launcher(state.username)

    # Its output, which echoes your layer's lines, stays in the activity log.
    Logger.info(
      "image build #{ref} begun#{if Keyword.get(opts, :cache, true), do: "", else: ", without podman's cache"}"
    )

    port =
      Port.open({:spawn_executable, MWTClient.Executable.find("bash")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 2_000},
        args: ["-c", Image.build_script(dir, ref, opts)],
        env:
          Enum.map(Msb.env(state.username), fn {k, v} ->
            {String.to_charlist(k), String.to_charlist(v)}
          end)
      ])

    %{state | build: port}
    |> Map.put(:build_began, System.monotonic_time(:millisecond))
    |> State.change(
      :image,
      &%{&1.image | building?: true, building: building, error: nil, log: []}
    )
    |> State.log(%{
      outcome: :vm,
      summary:
        "Building image #{ref}" <>
          if(Keyword.get(opts, :cache, true), do: "", else: ", without podman's cache"),
      details: [
        EventDetails.section("The build", [
          {"Image", ref},
          {"Your layer", {:code, layer}}
        ])
      ]
    })
  end

  @doc """
  A finished build becomes current. Builds beyond the newest the
  `vm_images` rule keeps go, except the one the VM was created from.
  """
  def built(state, %Build{} = build) do
    # The build script loaded it, with this MWT's msb.
    build = %{build | loaded_by: Msb.runtime_version()}
    builds = [build | Enum.reject(state.builds, &(&1.ref == build.ref))]

    {kept, removed} =
      Image.keep(
        builds,
        Enum.reject([state.created_ref], &is_nil/1),
        kept_count(state.username, "vm_images")
      )

    state =
      state
      |> State.change(:builds, fn _ -> kept end)
      |> State.change(
        :image,
        &%{&1.image | tag: build.ref, loaded?: true, building?: false, building: nil, error: nil}
      )
      |> State.log(%{
        outcome: :vm,
        summary: "Image #{build.ref} built",
        details: [
          EventDetails.section("The build", [
            {"Image", build.ref},
            {"Last lines of its log",
             {:code, state.image.log |> Enum.take(30) |> Enum.reverse() |> Enum.join("\n")}}
          ])
        ]
      })
      |> State.changed()

    if removed == [] do
      state
    else
      refs = Enum.map(removed, & &1.ref)
      username = state.username

      state
      |> State.log(%{
        outcome: :vm,
        summary: "Older images deleted: #{Enum.join(refs, ", ")}",
        details: [
          EventDetails.section("Images", [
            {"Deleted", {:list, refs}},
            {"Kept", {:list, Enum.map(kept, & &1.ref)}}
          ])
        ]
      })
      |> State.task(:delete_builds, fn -> Enum.each(refs, &Image.delete(username, &1)) end)
    end
  end

  @doc """
  Adds a line of the build's output to its log, which keeps the last 400.
  """
  def build_line(state, line) do
    image = %{state.image | log: Enum.take([line | state.image.log], @build_log_limit)}
    State.broadcast(state, {:sandbox_build_line, line})
    %{state | image: image}
  end

  # How many of a kind the VM's retention rule keeps (`MWTClient.Storage.Retention`);
  # with the rule off, every one.
  defp kept_count(username, key) do
    case MWTClient.Storage.Retention.rule(username, key).count do
      nil -> 1_000_000
      count -> count
    end
  end
end
