defmodule MWTClient.Sandbox.Server.Edits do
  @moduledoc """
  The changes agents propose to what you have (`MWTClient.Sandbox.Edit`),
  in the sandbox server's state (`state.edits`): checked as they are
  proposed, exactly as your own edit from the thing's form is; shown on
  its page, field by field; applied only as you accept them there, as
  your own edit would be saved; dropped as you decline them, or with the
  thing they change.

  The agent waits on an ask, as for anything it proposes: accepting
  answers it, declining refuses it. Its pattern (`edit grant:ID`, `edit
  credential:ID`, …) is its own, so turning the grant on answers nothing
  of it.
  """

  alias MWTClient.Sandbox.{Approval, Credential, Edit, FormFields, Grant, Network, Proposal}
  alias MWTClient.Sandbox.Server.{Approvals, Grants, Resources, State}

  @doc "The changes waiting for you, oldest first."
  @spec all(map()) :: [Edit.t()]
  def all(state), do: Map.get(state, :edits, [])

  @doc "The change waiting on `target`, or nil."
  @spec find(map(), Edit.target()) :: Edit.t() | nil
  def find(state, target), do: Enum.find(all(state), &(&1.target == target))

  @doc """
  An agent's change to what it names (`mwt propose WANTED --edit NAME`),
  checked: what it names exists, is yours to accept changes to, and the
  fields it gives make what your own edit would accept. `said` is who
  proposed it and why. Returns the change to save, the ask the agent waits
  on, and the change of the same thing it replaces, or nil; or
  `{:error, reason}`. Nothing is saved here.
  """
  def proposal(state, wanted, name, ask, said) do
    known = %{
      grants: state.grants,
      credentials: Map.get(state, :credentials, []),
      networks: Map.get(state, :networks, [])
    }

    with :ok <- edit_options(ask),
         {:ok, thing} <- Proposal.edit_target(wanted, name, known),
         kind = Edit.thing(thing),
         target = Edit.target(thing),
         previous = find(state, target),
         :ok <- Approvals.room(state, previous),
         {:ok, fields} <- fields(Proposal.edit_fields(kind, placed(state, kind, ask))),
         edit = %Edit{
           target: target,
           thing: kind,
           name: thing.name,
           fields: fields,
           proposal: Proposal.stamp(said, State.now())
         },
         {:ok, _thing, _now, changes} <- preview(state, edit),
         :ok <- something(changes, thing) do
      {:ok, edit, ask(edit, thing, changes, said, previous), previous}
    end
  end

  # Options that start something new, and so don't change what you have.
  defp edit_options(ask) do
    given = fn key -> ask |> Map.get(key) |> present?() end

    cond do
      given.(:preset) -> {:error, {:edit_option, "--preset"}}
      given.(:fill) -> {:error, {:edit_option, "--fill"}}
      given.(:over) -> {:error, {:edit_option, "--over"}}
      true -> :ok
    end
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value) when is_map(value), do: map_size(value) > 0
  defp present?(_value), do: false

  # A saved command's folder, when the agent names one, as this machine
  # has it; nothing else has a folder.
  defp placed(state, :command_action, ask) do
    if ask |> Map.get(:dir) |> State.to_text() |> String.trim() == "",
      do: Map.delete(ask, :dir),
      else: Approvals.place(state, {:over, :machine, %{}}, ask)
  end

  defp placed(_state, _kind, ask), do: Map.delete(ask, :dir)

  defp fields({:ok, fields}), do: {:ok, fields}
  defp fields({:error, message}), do: {:error, {:proposal, message}}

  defp something([], thing), do: {:error, {:edit_nothing, thing.name}}
  defp something(_changes, _thing), do: :ok

  # The ask the agent waits on: answered as you accept or decline the
  # change on the page of what it changes.
  defp ask(edit, thing, changes, said, previous) do
    {grant_id, resource} =
      case edit.target do
        {:grant, id} -> {id, nil}
        resource -> {nil, resource}
      end

    %Approval{
      id: Approval.new_id("ask"),
      kind: :activation,
      grant_id: grant_id,
      resource: resource,
      title: "Review changes to #{thing.name}",
      agent: said.agent,
      thread: said.thread,
      minutes: said.minutes,
      reason: said.reason,
      pattern: pattern(edit.target),
      proposal: %{
        kind: kind_of(thing),
        parent_name: nil,
        updated: previous != nil,
        edit: true
      },
      requested_at: State.now(),
      deadline: DateTime.add(State.now(), Approvals.activation_hold_seconds(), :second),
      claims: [
        {"Reason", said.reason},
        {"It changes", Enum.map_join(changes, ", ", & &1.label)}
      ]
    }
  end

  defp pattern({kind, id}), do: "edit #{kind}:#{id}"

  defp kind_of(%Credential{}), do: :credential
  defp kind_of(%Network{}), do: :network
  defp kind_of(%Grant{kind: kind}), do: kind

  @doc """
  Keeps `edit`, replacing the change of the same thing it replaces.
  """
  def save(state, %Edit{} = edit, previous) do
    words = if previous, do: "changes proposed again", else: "changes proposed"

    state
    |> State.change(:edits, fn state ->
      Enum.reject(all(state), &(&1.target == edit.target)) ++ [edit]
    end)
    |> State.log(%{
      outcome: :grant,
      summary: "#{edit.name}: #{words} by #{edit.proposal.agent} · to review",
      grant_id: grant_id(edit.target)
    })
    |> State.changed()
  end

  @doc """
  What `edit` makes of the thing it changes as it is now: `{:ok, thing,
  changed, changes}`, the thing, the thing changed, and each field that
  changes (`MWTClient.Sandbox.Edit.changes/3`); or `{:error, reason}`:
  `:not_found` for a thing gone, or the form's errors by field when the
  change doesn't fit the thing as it is now. Nothing is saved.
  """
  def preview(state, %Edit{} = edit) do
    with {:ok, thing} <- current(state, edit.target),
         before = FormFields.current(thing),
         {:ok, changed} <- build(state, thing, Map.merge(before, edit.fields)) do
      {:ok, thing, changed,
       Edit.changes(edit.thing, before, Map.merge(before, FormFields.current(changed)))}
    else
      {:error, errors} when is_map(errors) -> {:error, {:proposal, Proposal.refusal(errors)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Each change waiting, as its page shows it: the change, what it changes
  now, what deserves a second look in a script or a mint it changes,
  which runs on your machine as you, and why it can't be accepted as it
  is, or nil.
  """
  @spec views(map()) :: [
          %{
            edit: Edit.t(),
            changes: [Edit.change()],
            hints: [String.t()],
            error: String.t() | nil
          }
        ]
  def views(state) do
    Enum.map(all(state), fn edit ->
      case preview(state, edit) do
        {:ok, _thing, changed, changes} ->
          %{edit: edit, changes: changes, hints: hints(changed, changes, state), error: nil}

        {:error, reason} ->
          %{edit: edit, changes: [], hints: [], error: error_words(reason)}
      end
    end)
  end

  # A saved command whose script or parameters change is read again, as
  # one proposed is; a mint the agent changes runs as you, unasked.
  defp hints(%Grant{kind: :command, script: script} = changed, changes, state)
       when is_binary(script) do
    if Enum.any?(changes, &(&1.field in ["script", "schema", "dir"])),
      do:
        MWTClient.Sandbox.Param.hints(changed.params, script) ++
          MWTClient.Sandbox.HostCommand.hints(script, state.grants),
      else: []
  end

  defp hints(%Credential{source: {:minted, command}}, changes, state) do
    if Enum.any?(changes, &(&1.field in ["mint", "source"])),
      do: [
        "Its mint is a command the agent wrote. It runs on this machine as you, outside any bubble, each time the value is needed, with no ask."
        | MWTClient.Sandbox.HostCommand.hints(command, state.grants)
      ],
      else: []
  end

  defp hints(_changed, _changes, _state), do: []

  defp error_words({:proposal, message}),
    do: "It doesn't fit as it is now: #{message}"

  defp error_words(:built_in), do: "It is MWT's own: nothing of it can change."
  defp error_words(_reason), do: "What it changes is gone."

  @doc """
  You accepted the change waiting on `target`, on its page, as it showed
  `revision`: saved as your own edit from its form would be, and the
  agent waiting on it hears so. `{:ok, state, thing}`, the thing as it is
  now, or `{:error, reason}`: `:not_found`, `:changed` (the agent proposed
  it again since the page showed it), or why it no longer fits.
  """
  def accept(state, target, revision) do
    with %Edit{} = edit <- find(state, target) || {:error, :not_found},
         true <- Proposal.accepts?(edit.proposal, revision) || {:error, :changed},
         {:ok, thing} <- current(state, target),
         attrs = Map.merge(FormFields.current(thing), edit.fields),
         summary = "#{thing.name}: changes #{edit.proposal.agent} proposed, accepted by you",
         {:ok, state, changed} <- apply_to(state, thing, attrs, summary) do
      state =
        state
        |> State.change(:edits, fn state -> Enum.reject(all(state), &(&1.target == target)) end)
        |> settle(target, :allowed, :accepted, :allow)
        |> State.changed()

      {:ok, state, changed}
    else
      {:error, errors} when is_map(errors) -> {:error, {:proposal, Proposal.refusal(errors)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  You declined the change waiting on `target`: dropped, what it would have
  changed as it was, and the agent waiting on it hears so.
  """
  def decline(state, target) do
    case find(state, target) do
      nil ->
        state

      edit ->
        state
        |> State.change(:edits, fn state -> Enum.reject(all(state), &(&1.target == target)) end)
        |> settle(target, :denied, :decline, {:deny, :by_you})
        |> State.log(%{
          outcome: :grant,
          summary: "#{edit.name}: changes #{edit.proposal.agent} proposed, declined by you",
          grant_id: grant_id(target)
        })
        |> State.changed()
    end
  end

  @doc """
  Drops the change waiting on `target`, which goes: the agent waiting on
  it hears it is gone. Nothing is logged: its removal is.
  """
  def drop(state, target) do
    case find(state, target) do
      nil ->
        state

      _edit ->
        state
        |> State.change(:edits, fn state -> Enum.reject(all(state), &(&1.target == target)) end)
        |> settle(target, :denied, :gone, {:deny, :by_you})
    end
  end

  # The asks waiting on the change to `target`, settled as `status` with
  # `decision`, and the agents held on them answered.
  defp settle(state, target, status, decision, outcome) do
    pattern = pattern(target)

    state.approvals
    |> Enum.filter(&(&1.status == :waiting and &1.kind == :activation and &1.pattern == pattern))
    |> Enum.reduce(state, fn approval, acc ->
      acc
      |> Approvals.settle(approval, status, decision)
      |> Approvals.answer_waiters(approval, outcome)
    end)
  end

  # The thing `target` names, as it is now; one still to review or MWT's
  # own takes no change.
  defp current(state, {:grant, id}), do: found(Enum.find(state.grants, &(&1.id == id)))

  defp current(state, {:credential, id}),
    do: found(Enum.find(Map.get(state, :credentials, []), &(&1.id == id)))

  defp current(state, {:network, id}),
    do: found(Enum.find(Map.get(state, :networks, []), &(&1.id == id)))

  defp found(nil), do: {:error, :not_found}

  defp found(thing) do
    if Edit.thing(thing), do: {:ok, thing}, else: {:error, :built_in}
  end

  # The thing changed, as its form builds your edit.
  defp build(state, %Grant{} = grant, attrs),
    do: Grants.edit_grant(grant, attrs, state.grants, Map.get(state, :credentials, []))

  defp build(_state, %Credential{} = credential, attrs) do
    case Resources.edited_credential(credential, attrs) do
      {:ok, changed, _value} -> {:ok, changed}
      {:error, errors} -> {:error, errors}
    end
  end

  defp build(_state, %Network{} = network, attrs), do: Resources.edited_network(network, attrs)

  # The thing changed, saved as your edit from its form is.
  defp apply_to(state, %Grant{} = grant, attrs, summary),
    do: Grants.update(state, grant, attrs, summary)

  defp apply_to(state, %Credential{id: id}, attrs, summary),
    do: Resources.update_credential(state, id, attrs, summary)

  defp apply_to(state, %Network{id: id}, attrs, summary),
    do: Resources.update_network(state, id, attrs, summary)

  defp grant_id({:grant, id}), do: id
  defp grant_id(_resource), do: nil
end
