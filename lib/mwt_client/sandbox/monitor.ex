defmodule MWTClient.Sandbox.Monitor do
  @moduledoc """
  What the VM is doing, every five seconds while it runs: its CPU, memory,
  load, disks, network and busiest processes as the VM sees them, and what
  it costs this machine.

  One process per unlocked identity, started by `MWTClient.Vault.Store`
  after `MWTClient.Sandbox.Server`, which it asks whether the VM runs.
  While it doesn't, nothing is read. A sample is one `msb exec` of a short
  script (`MWTClient.Sandbox.Monitor.Sample`), a look at this machine's
  `/proc` for the VM's bubble and everything under it
  (`MWTClient.Sandbox.Monitor.Host`), and the host space each disk image
  takes. It also uses MemoryControl to return RAM under host pressure or
  restore guest headroom. All of it runs in a task, never in this process, and a tick that
  comes while one still runs is skipped.

  When you ask (`reclaim/1`), it frees the VM's cold cache and packs its
  memory (`MemoryControl.reclaim/1`) in a task of its own, one at a time,
  while samples go on: they show the memory coming back.

  CPU and network are rates between two samples, so the first sample after
  the VM starts has none. The last ten minutes are kept, in memory only,
  for the charts. After each sample, `snapshot/1` goes to the identity's
  pages as `{:sandbox_monitor, snapshot}` on the sandbox's topic
  (`MWTClient.Sandbox.Server.topic/1`).

  Tests set `config :mwt_client, MWTClient.Sandbox.Monitor, guest: guest,
  proc_root: path` to put a VM and a `/proc` of their own in place of the
  real ones, and send `:tick` themselves: the clock only runs where the
  sandbox runs VMs.
  """

  use GenServer

  require Logger

  alias MWTClient.Sandbox.{Disks, EventDetails, MemoryControl, Projects, Server, Sockets}
  alias MWTClient.Sandbox.Monitor.{Host, Sample}
  alias MWTClient.Sandbox.Server.State
  alias MWTClient.Vault.Store

  @interval_ms 5_000
  @tasks MWTClient.Sandbox.TaskSupervisor
  # The samples a crash's record lists: five minutes.
  @crash_points 60

  @type snapshot :: %{
          latest: Sample.t() | nil,
          history: [Sample.point()],
          error: String.t() | nil,
          interval_ms: pos_integer(),
          reclaim: reclaim()
        }

  @typedoc """
  Giving this machine back what the VM doesn't use (`reclaim/1`): whether it
  runs now, and the last time it ran since the VM started, or nil: how much
  was free in pieces then, how much cold cache it freed, and why it failed.
  """
  @type reclaim :: %{
          running: boolean(),
          last:
            %{
              at: DateTime.t(),
              scattered: non_neg_integer(),
              cache: non_neg_integer() | nil,
              error: String.t() | nil
            }
            | nil
        }

  def start_link(opts) do
    username = Keyword.fetch!(opts, :username)
    GenServer.start_link(__MODULE__, opts, name: Store.via(__MODULE__, username))
  end

  @doc """
  The latest sample, or nil while the VM isn't running; the last ten
  minutes of points, oldest first; and why the last sample failed, or nil.
  Empty when the identity is locked.
  """
  @spec snapshot(String.t()) :: snapshot()
  def snapshot(username) do
    case Store.whereis(__MODULE__, username) do
      nil ->
        empty()

      pid ->
        try do
          GenServer.call(pid, :snapshot)
        catch
          :exit, _ -> empty()
        end
    end
  end

  defp empty,
    do: %{
      latest: nil,
      history: [],
      error: nil,
      interval_ms: @interval_ms,
      reclaim: %{running: false, last: nil}
    }

  @doc """
  Frees the VM's cold cache and packs its memory now, so this machine takes
  back both, and what was free in pieces (`MemoryControl.reclaim/1`).
  Refused while it already runs, before the VM's first sample, and when the
  VM reports no free memory, as nothing freed would then come back.
  """
  @spec reclaim(String.t()) :: :ok | {:error, :running | :vm_not_running | :not_reported}
  def reclaim(username) do
    case Store.whereis(__MODULE__, username) do
      nil -> {:error, :vm_not_running}
      pid -> GenServer.call(pid, :reclaim)
    end
  end

  @doc """
  What a snapshot says of the VM's last minutes, as sections of an
  activity-log event (`MWTClient.Sandbox.EventDetails`): for a VM that
  stopped by itself, while the snapshot still has the samples of the run
  that ended. Its last sample (memory, what MWT last asked the VM to have,
  this machine's available RAM, load, the busiest processes) and, a line
  each, the last #{@crash_points} samples' memory. Empty without a sample.
  """
  @spec crash_details(snapshot()) :: [MWTClient.Sandbox.EventDetails.section()]
  def crash_details(%{latest: nil}), do: []

  def crash_details(%{latest: latest, history: history}) do
    memory = latest.memory
    control = latest.memory_control || %{}
    {one, five, fifteen} = latest.load

    [
      EventDetails.section("Its last sample", [
        {"Taken at", clock(latest.at) <> " UTC"},
        {"Memory",
         "used #{mib(memory.used)} MiB, cache #{mib(memory.cache)} MiB, " <>
           "available #{mib(memory.available)} MiB of #{mib(memory.total)} MiB"},
        {"RAM MWT asked for",
         control[:target_mib] &&
           "#{control.target_mib} MiB (boots with #{control.minimum_mib}, at most #{control.maximum_mib})"},
        {"This machine's available RAM",
         if(is_integer(control[:host_available]), do: "#{mib(control.host_available)} MiB")},
        {"Load", "#{one} #{five} #{fifteen}, on #{latest.cpus} CPUs"},
        {"Most memory", {:list, Enum.map(latest.processes_by_memory, &process_words/1)}},
        {"Most CPU", {:list, Enum.map(latest.processes, &process_words/1)}}
      ]),
      EventDetails.section("Its last minutes, in MiB", [
        {"Every #{div(@interval_ms, 1000)} s",
         {:code, minutes(Enum.take(history, -@crash_points))}}
      ])
    ]
  end

  defp process_words(process) do
    cpu = if process.cpu, do: ", #{Float.round(process.cpu * 1.0, 1)}% CPU", else: ""
    "#{process.name} (#{process.pid}): #{mib(process.rss)} MiB#{cpu}"
  end

  defp minutes(points) do
    header = ["time", "cpu %", "used", "cache", "free", "total", "asked", "host free"]

    rows =
      Enum.map(points, fn point ->
        [
          clock(point.at),
          point.cpu && Float.round(point.cpu * 1.0, 1),
          point.mem_used && mib(point.mem_used),
          point.mem_cache && mib(point.mem_cache),
          point[:mem_available] && mib(point.mem_available),
          point[:mem_total] && mib(point.mem_total),
          point[:mem_target_mib],
          point[:host_available] && mib(point.host_available)
        ]
      end)

    Enum.map_join([header | rows], "\n", fn row ->
      Enum.map_join(row, " ", &String.pad_leading(to_string(&1 || "-"), 9))
    end)
  end

  defp clock(at), do: Calendar.strftime(at, "%H:%M:%S")

  @impl true
  def init(opts) do
    MWTClient.LogFile.tag(Keyword.fetch!(opts, :username), :sandbox)

    state = %{
      username: Keyword.fetch!(opts, :username),
      task: nil,
      started_at: nil,
      counters: nil,
      latest: nil,
      history: [],
      error: nil,
      reclaiming: nil,
      reclaimed: nil
    }

    # An interval timer, as the sandbox's own loops: a tick lost while the
    # module is compiled again in development doesn't end the loop.
    if State.external?() do
      {:ok, _} = :timer.send_interval(@interval_ms, :tick)
      send(self(), :tick)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:snapshot, _from, state), do: {:reply, snapshot_of(state), state}

  def handle_call(:reclaim, _from, state) do
    cond do
      state.reclaiming ->
        {:reply, {:error, :running}, state}

      is_nil(state.latest) ->
        {:reply, {:error, :vm_not_running}, state}

      is_nil(state.latest.memory.scattered) ->
        {:reply, {:error, :not_reported}, state}

      true ->
        username = state.username
        task = Task.Supervisor.async_nolink(@tasks, fn -> give_back(username) end)
        state = %{state | reclaiming: %{task: task, scattered: state.latest.memory.scattered}}
        broadcast(state)
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info(:tick, %{task: nil} = state) do
    username = state.username
    task = Task.Supervisor.async_nolink(@tasks, fn -> measure(username) end)
    {:noreply, %{state | task: task}}
  end

  def handle_info(:tick, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, take(%{state | task: nil}, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    {:noreply,
     failed(%{state | task: nil}, "Reading the VM failed: " <> Exception.format_exit(reason))}
  end

  def handle_info({ref, result}, %{reclaiming: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, reclaimed(state, result)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{reclaiming: %{task: %Task{ref: ref}}} = state
      ) do
    {:noreply, reclaimed(state, {:error, Exception.format_exit(reason)})}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp reclaimed(%{reclaiming: %{scattered: scattered}} = state, result) do
    {cache, error} =
      case result do
        {:ok, cache} ->
          {cache, nil}

        {:error, reason} when is_binary(reason) or reason == :vm_not_running ->
          {nil, Projects.explain(reason)}

        {:error, reason} ->
          {nil, inspect(reason)}
      end

    if error do
      Logger.warning("Returning the VM's memory failed: #{error}",
        user: state.username,
        system: :sandbox
      )
    else
      Logger.info(
        "Returned the VM's memory when asked: freed #{mib(cache)} MiB of cold cache, " <>
          "packed #{mib(scattered)} MiB free in pieces",
        user: state.username,
        system: :sandbox
      )
    end

    last = %{
      at: DateTime.utc_now() |> DateTime.truncate(:second),
      scattered: scattered,
      cache: cache,
      error: error
    }

    state = %{state | reclaiming: nil, reclaimed: last}
    broadcast(state)
    state
  end

  defp mib(bytes), do: div(bytes, 1024 * 1024)

  defp take(state, :skip), do: state

  # Stopped: the latest sample is no longer what the VM does. The history
  # stays, and ages out.
  defp take(state, :stopped) do
    stopped = %{state | started_at: nil, counters: nil, latest: nil, error: nil}
    if stopped != state, do: broadcast(stopped)
    stopped
  end

  defp take(state, {:error, started_at, text}), do: failed(since(state, started_at), text)

  defp take(state, {:ok, started_at, reading}) do
    state = since(state, started_at)
    {sample, counters} = Sample.build(reading, state.counters)

    state = %{
      state
      | counters: counters,
        latest: sample,
        error: nil,
        history: Sample.remember(state.history, Sample.point(sample))
    }

    broadcast(state)
    # The firewall watches the busiest processes for one that never rests.
    Server.cast(state.username, {:processes, sample.processes})
    state
  end

  # A VM started again since the last sample is not compared with it, nor
  # is what was given back from the one before.
  defp since(%{started_at: started_at} = state, started_at), do: state

  defp since(state, started_at),
    do: %{state | started_at: started_at, counters: nil, reclaimed: nil}

  defp failed(%{error: text} = state, text), do: state

  defp failed(state, text) do
    state = %{state | error: text}
    broadcast(state)
    state
  end

  defp snapshot_of(state),
    do: %{
      latest: state.latest,
      history: state.history,
      error: state.error,
      interval_ms: @interval_ms,
      reclaim: %{running: state.reclaiming != nil, last: state.reclaimed}
    }

  defp broadcast(state) do
    Phoenix.PubSub.broadcast(
      MWTClient.PubSub,
      Server.topic(state.username),
      {:sandbox_monitor, snapshot_of(state)}
    )
  end

  ## In the task

  defp measure(username) do
    config = Application.get_env(:mwt_client, __MODULE__, [])

    case vm(username) do
      %{vm: %{status: :running} = vm, dir: dir} ->
        with {:ok, guest} <- guest(username, vm, config),
             {:ok, output} <- guest.exec.(["sh", "-c", Sample.script(), "mwt-monitor", "/proc"]),
             {:ok, reading} <- Sample.parse(output) do
          {:ok, vm.started_at,
           %{
             at: DateTime.utc_now() |> DateTime.truncate(:millisecond),
             guest: reading,
             host: host(username, Keyword.get(config, :proc_root, "/proc")),
             host_used: host_used(dir),
             memory_control: balance(username, reading.memory, config)
           }}
        else
          {:error, reason} -> {:error, vm.started_at, Projects.explain(reason)}
        end

      %{vm: _stopped} ->
        :stopped

      nil ->
        :skip
    end
  end

  defp give_back(username) do
    config = Application.get_env(:mwt_client, __MODULE__, [])

    case vm(username) do
      %{vm: %{status: :running} = vm} ->
        with {:ok, guest} <- guest(username, vm, config), do: MemoryControl.reclaim(guest)

      _stopped_or_restarting ->
        {:error, :vm_not_running}
    end
  end

  defp balance(username, memory, config) do
    if State.external?() do
      MemoryControl.balance(username, memory, Keyword.get(config, :proc_root, "/proc"))
    end
  end

  # The sandbox may be starting again after a crash: this tick is skipped.
  defp vm(username) do
    Server.call(username, :projects)
  catch
    :exit, _ -> nil
  end

  defp guest(username, vm, config) do
    case Keyword.fetch(config, :guest) do
      {:ok, guest} -> {:ok, guest}
      :error -> Projects.guest(username, vm)
    end
  end

  defp host(username, proc_root) do
    with {:ok, text} <- File.read(Sockets.host_path(username, "bubble.pid")),
         {pid, _} <- Integer.parse(String.trim(text)) do
      Host.read(pid, proc_root)
    else
      _ -> nil
    end
  end

  defp host_used(dir) do
    paths = Disks.paths(dir)

    Map.new([:work, :home, :cache], fn name ->
      path = Map.fetch!(paths, name)
      {name, if(File.regular?(path), do: Disks.used(path))}
    end)
  end
end
