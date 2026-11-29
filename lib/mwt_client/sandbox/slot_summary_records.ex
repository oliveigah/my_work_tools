defmodule MWTClient.Sandbox.SlotSummaryRecords do
  @moduledoc """
  The entries in an active slot timeline, kept in the identity's encrypted
  library. The VM's branch identifies the task by a token. Once a handoff
  ends, a later handoff of that branch uses a new group of entries.
  """

  alias MWTClient.Storage
  alias MWTClient.Storage.Values

  # What the VM writes here, it writes into your library: at most this
  # much of it in one entry, and this many entries in one timeline.
  @max_title 4 * 1024
  @max_detail 256 * 1024
  @max_entries 500

  @doc "The most entries one timeline keeps, and lists."
  def max_entries, do: @max_entries

  @doc """
  Appends an entry to the given task's timeline: `:ok`, or why not, when
  the entry or the timeline is over its limit.
  """
  def append(username, project, task, group, entry) do
    cond do
      byte_size(entry.title) > @max_title ->
        {:error, "The title is over 4 KiB. Say it in a line, and put the rest in --details."}

      byte_size(entry.detail) > @max_detail ->
        {:error, "The details are over 256 KiB. Keep what was asked and decided, in fewer words."}

      true ->
        Storage.run(username, :library, &insert(&1, project, task, group, entry))
    end
  end

  defp insert(repo, project, task, group, entry) do
    %{rows: [[count]]} =
      repo.query!(
        """
        SELECT COUNT(*) FROM slot_summary_entries
        WHERE project = ? AND task = ? AND handoff_group = ?
        """,
        [project, task, group]
      )

    if count >= @max_entries do
      {:error,
       "This task's timeline holds #{@max_entries} entries, the most it keeps. Skip updates until it is handed off."}
    else
      repo.query!(
        """
        INSERT INTO slot_summary_entries (project, task, handoff_group, at, kind, title, detail)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        [
          project,
          task,
          group,
          Values.time(entry.at),
          Atom.to_string(entry.kind),
          entry.title,
          entry.detail
        ]
      )

      :ok
    end
  end

  @doc "Returns entries recorded while a handoff was ended to its reopened timeline."
  def rejoin(repo, ended_group, waiting_group, task) do
    repo.query!(
      """
      UPDATE slot_summary_entries SET handoff_group = ?
      WHERE handoff_group = ? AND (? IS NULL OR task = ?)
      """,
      [waiting_group, ended_group, task, task]
    )

    :ok
  end

  @doc """
  The entries for this task and handoff group, oldest first: the latest
  `max_entries/0`, since a timeline that rejoined another may hold more.
  """
  def list(_username, _project, nil, _group), do: []

  def list(username, project, task, group) do
    Storage.run(username, :library, fn repo ->
      repo.query!(
        """
        SELECT at, kind, title, detail FROM slot_summary_entries
        WHERE project = ? AND task = ? AND handoff_group = ?
        ORDER BY id DESC
        LIMIT ?
        """,
        [project, task, group, @max_entries]
      ).rows
    end)
    |> Enum.reverse()
    |> Enum.map(fn [at, kind, title, detail] ->
      %{at: Values.from_time(at), kind: kind(kind), title: title, detail: detail}
    end)
  end

  defp kind("status"), do: :status
  defp kind("prompt"), do: :prompt
end
