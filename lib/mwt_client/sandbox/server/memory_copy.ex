defmodule MWTClient.Sandbox.Server.MemoryCopy do
  @moduledoc """
  MWT's copy of the VM's memory on this machine
  (`MWTClient.Sandbox.Memory.copy_out/4`), in the sandbox server's state.

  A copy is due every minute while the VM runs, once it has started, and
  with the workspace's Sync; the stop and every create make one more
  before the VM goes (`MWTClient.Sandbox.Server.Machine`). None runs while
  the VM is busy or isolated, nor before there is a workspace to hold it,
  nor while OptMem is off (`MWTClient.Sandbox.Settings.optmem?/1`): then
  nothing the VM wrote comes to this machine this way.
  One runs at a time, in a task, which lifecycle tasks wait for
  (`MWTClient.Sandbox.Server.Copying`).

  What it knows of the copy (`known`) is held in memory only: the first
  copy after MWT starts compares every file. What the activity log gets is
  what you would want to know: a copy failing, copying again, and the VM
  changing its memory so that MWT set its copy's files aside. Not each copy.

  Runs in the server's process; the copy itself runs in a task.
  """

  alias MWTClient.Sandbox.{EventDetails, Memory, Projects, Settings, Workspace}
  alias MWTClient.Sandbox.Server.{Firewall, ShareSync, State, Values}

  @doc "Starts a copy when one may run now; else the state as it is."
  @spec start(map()) :: map()
  def start(state) do
    case copy_job(state) do
      nil ->
        state

      job ->
        if :memory_copy in Map.values(state.tasks),
          do: state,
          else: State.task(state, :memory_copy, fn -> run(job) end)
    end
  end

  @doc """
  What a copy needs, taken in the server's process for a task to run it
  with `run/1`: nil when none may run now.
  """
  @spec copy_job(map()) :: map() | nil
  def copy_job(state) do
    root = ShareSync.root(state)

    with true <- state.vm.status == :running and state.vm.busy == nil and root != nil,
         true <- Settings.optmem?(state.settings),
         false <- Firewall.isolated?(state),
         {:ok, guest} <- Projects.guest(state.username, %{status: :running, name: state.vm.name}) do
      %{guest: guest, root: root, known: state.memory_copy, secrets: Values.secrets(state)}
    else
      _not_now -> nil
    end
  end

  @doc "Runs a copy `copy_job/1` made: what `finished/2` takes."
  @spec run(map() | nil) :: term()
  def run(nil), do: nil
  def run(job), do: Memory.copy_out(job.guest, job.root, job.known, job.secrets)

  @doc "Takes what a copy's task returned."
  @spec finished(map(), term()) :: map()
  def finished(state, {%{status: status} = known, finding}) do
    before = state.memory_copy && state.memory_copy.status

    state
    |> State.change(:memory_copy, fn _ -> known end)
    |> log_change(before, status)
    |> observe(finding)
  end

  def finished(state, _crashed_or_none), do: state

  defp log_change(state, before, status) do
    error_before = before && before.error

    state =
      cond do
        status.error && status.error != error_before ->
          State.log(state, %{
            outcome: :vm,
            summary: "Copying the VM's memory to this machine failed",
            details: [EventDetails.section("What failed", [{"Error", {:code, status.error}}])]
          })

        error_before && is_nil(status.error) ->
          State.log(state, %{
            outcome: :vm,
            summary: "The VM's memory is copied to this machine again"
          })

        true ->
          state
      end

    if status.set_aside && status.set_aside != (before && before.set_aside),
      do:
        State.log(state, %{
          outcome: :vm,
          summary:
            "The VM changed its memory: what MWT's copy held is kept in #{status.set_aside}"
        }),
      else: state
  end

  defp observe(state, nil), do: state

  defp observe(state, {:value, grant, path}) do
    {_verdict, state} =
      Firewall.observe(state, {:value, grant, "optmem/#{path}", :workspace})

    state
  end

  @doc "Where the copy is, for the pages: nil while there is no workspace."
  @spec path(map()) :: Path.t() | nil
  def path(state),
    do: with(root when is_binary(root) <- ShareSync.root(state), do: Workspace.memory(root))
end
