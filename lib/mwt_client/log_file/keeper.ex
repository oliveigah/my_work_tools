defmodule MWTClient.LogFile.Keeper do
  @moduledoc """
  Applies the log's `days` and `mb` (`MWTClient.LogFile`): at start, every
  minute, and when the settings change.

  Erlang's handler archives the file past its size; with an age limit,
  this archives it too once its first line is a day old, so an archive
  holds about a day at most. Then archives last changed more than `days`
  ago go, and the oldest go while the log takes more than `mb`. A minute
  apart, a burst of lines overshoots `mb` by at most what a minute writes,
  bounded by the handler's own count of archives.
  """

  use GenServer

  require Logger

  alias MWTClient.LogFile

  @every_ms 60_000
  @day 86_400
  @mb 1_048_576

  @doc false
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))

  @doc "Applies the settings now; nothing when the keeper isn't running."
  @spec keep() :: :ok
  def keep do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :keep, 30_000)
    end
  end

  @doc """
  What to do with the log's files for these settings at `now`: whether to
  archive the file being written (its first line from `first_at`), and
  which archives to remove. Files come as `MWTClient.LogFile.files/0`
  gives them, the one being written first and the oldest last.
  """
  @spec plan([LogFile.file()], LogFile.settings(), DateTime.t(), DateTime.t() | nil) ::
          %{rotate: boolean(), remove: [LogFile.file()]}
  def plan(files, settings, now, first_at) do
    {current, archives} = Enum.split_with(files, &(&1.archive == nil))

    rotate =
      settings.days != nil and current != [] and first_at != nil and
        DateTime.diff(now, first_at) > @day

    old =
      if settings.days,
        do: Enum.filter(archives, &(DateTime.diff(now, &1.at) > settings.days * @day)),
        else: []

    kept = archives -- old
    room = settings.mb * @mb - (current |> Enum.map(& &1.bytes) |> Enum.sum())
    %{rotate: rotate, remove: old ++ over(Enum.reverse(kept), room)}
  end

  # Oldest first: what doesn't fit once the newer ones are counted.
  defp over(oldest_first, room) do
    total = oldest_first |> Enum.map(& &1.bytes) |> Enum.sum()

    {remove, _left} =
      Enum.reduce(oldest_first, {[], total}, fn file, {remove, left} ->
        if left > room, do: {[file | remove], left - file.bytes}, else: {remove, left}
      end)

    Enum.reverse(remove)
  end

  @impl true
  def init(:ok) do
    LogFile.said_table()
    send(self(), :keep)
    {:ok, %{}}
  end

  @impl true
  def handle_call(:keep, _from, state) do
    keep_now()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:keep, state) do
    keep_now()
    if every = every_ms(), do: Process.send_after(self(), :keep, every)
    {:noreply, state}
  end

  defp keep_now do
    settings = LogFile.settings()
    files = LogFile.files()
    current = Enum.find(files, &(&1.archive == nil))
    plan = plan(files, settings, DateTime.utc_now(), LogFile.first_at(current))

    if plan.rotate, do: LogFile.rotate()

    # Archiving renamed the archives: remove by what each held, read again.
    remove =
      if plan.rotate,
        do: plan(LogFile.files(), settings, DateTime.utc_now(), nil).remove,
        else: plan.remove

    Enum.each(remove, &File.rm(&1.path))

    if remove != [] do
      bytes = remove |> Enum.map(& &1.bytes) |> Enum.sum()

      Logger.info(
        "log kept to #{LogFile.describe(settings)}: removed #{length(remove)} archives, #{bytes} bytes",
        system: :app
      )
    end
  end

  # Off in tests, which keep when they mean to.
  defp every_ms do
    :mwt_client |> Application.get_env(__MODULE__, []) |> Keyword.get(:every_ms, @every_ms)
  end
end
