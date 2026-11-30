defmodule MWTClient.LogFile do
  @moduledoc """
  MWT's log: one file for the app, `logs/mwt.log` under the data
  directory, holding what MWT did and what went wrong, enough to diagnose a
  problem afterwards from it alone.

  The log belongs to the application, not to an encrypted identity, and is
  written in the clear. Keep credentials, request and response bodies and
  what identities hold out of every message: log the kind of thing, its
  id, the host, the reason in words (`MWTClient.LogFile.Redact.words/1`),
  never a whole term from elsewhere. Crash and supervisor reports, which
  carry what a process held, go through `MWTClient.LogFile.Redact` first.

  Its settings are the app's, kept in `MWTClient.Preferences` under `"log"`
  and changed on the Storage page:

    * `level` - `"warning"` keeps problems only; `"info"`, the default,
      also what MWT does (an identity unlocked, the VM started, a handoff
      landed); `"debug"` also MWT's own detail (each git command, each
      connection the VM's proxy ended), to chase a bug;
    * `days` - archived files older than this go, and the file being
      written is archived once its first line is a day old, so a line lives
      at most a day past it; `nil` keeps them while there is room;
    * `mb` - the most the log takes on disk, the current file and its
      compressed archives together: past it, the oldest archives go.

  Erlang's handler (`:logger_std_h`) writes the file, archives it past a
  size and compresses what it archives; `MWTClient.LogFile.Keeper` applies
  `days` and `mb`.
  """

  require Logger

  alias MWTClient.LogFile.Formatter
  alias MWTClient.LogFile.Redact
  alias MWTClient.Preferences

  @handler :mwt_file
  @preference "log"
  @levels ~w(warning info debug)
  @defaults %{level: "info", days: 30, mb: 50}
  @limits %{days: 1..3650, mb: 5..10_000}
  @mb 1_048_576
  @largest_file 10 * @mb
  # What the end of the file is read for to find its latest problems.
  @tail 512 * 1024
  @problems ~w(warning error critical alert emergency)
  @said :mwt_log_said
  @known :mwt_log_known
  @shortest_known 4

  @type settings :: %{level: String.t(), days: pos_integer() | nil, mb: pos_integer()}

  @typedoc "A file of the log: the one being written, or an archive."
  @type file :: %{
          name: String.t(),
          path: Path.t(),
          bytes: non_neg_integer(),
          at: DateTime.t(),
          archive: non_neg_integer() | nil
        }

  @typedoc "One entry of the log, as read back."
  @type entry :: %{
          at: DateTime.t(),
          level: String.t(),
          metadata: %{String.t() => String.t()},
          message: String.t(),
          more: [String.t()]
        }

  @doc "The folder the log is in, under MWT's data directory unless configured otherwise."
  @spec dir() :: Path.t()
  def dir do
    Application.get_env(:mwt_client, :log_dir) || Path.join(MWTClient.Accounts.root(), "logs")
  end

  @doc "The file being written."
  @spec path() :: Path.t()
  def path, do: Path.join(dir(), "mwt.log")

  @doc """
  Starts the file handler before the application's supervised processes,
  with supervisors' reports, crash reports redacted
  (`MWTClient.LogFile.Redact`), and without supervisors' progress reports,
  one per process started.
  """
  @spec install() :: :ok | {:error, term()}
  def install do
    :ok = Redact.install()
    supervisor_reports()
    _ = :logger.add_primary_filter(:mwt_no_progress, {&:logger_filters.progress/2, :stop})
    known_table()
    console_redacted()

    settings = settings()
    path = path()

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- private_directory(Path.dirname(path)),
         :ok <-
           :logger.add_handler(@handler, :logger_std_h, %{
             level: handler_level(settings),
             filters: [mwt_debug: {&__MODULE__.debug_filter/2, []}],
             config:
               Map.merge(
                 %{file: String.to_charlist(path), compress_on_rotate: true},
                 rotation(settings)
               ),
             formatter:
               Formatter.new(
                 Logger.Formatter.new(
                   format: "$date $time $metadata[$level] $message\n",
                   metadata: [:user, :system, :request_id],
                   utc_log: true,
                   colors: [enabled: false]
                 ),
                 indent: true
               )
           }) do
      app_level(settings)
      private_file(path)
    end
  end

  # Created here, in the process that starts the application and stays
  # its supervisor's parent until it stops: no restart of one of MWT's
  # processes can take what it knows away.
  defp known_table do
    if :ets.whereis(@known) == :undefined,
      do: :ets.new(@known, [:named_table, :public, :set, read_concurrency: true])
  end

  # What the console prints, the terminal of a development server, the same.
  defp console_redacted do
    case :logger.get_handler_config(:default) do
      {:ok, %{formatter: {Formatter, _inner}}} ->
        :ok

      {:ok, %{formatter: inner}} ->
        :logger.update_handler_config(:default, :formatter, Formatter.new(inner))

      {:error, _none} ->
        :ok
    end
  end

  @doc """
  Says which values are secrets for sure, under `owner` (an identity whose
  sandbox holds them): each `{name, forms}`, a credential's name and the
  forms its value takes (`MWTClient.Sandbox.Secrets.forms/1`). Wherever
  one shows in a log line, the console's or the file's, `#secret<name>`
  is written instead (`MWTClient.LogFile.Formatter`). No forms forgets
  them: the identity locked. Forms shorter than 4 bytes are left out:
  they would match ordinary words.
  """
  @spec known(term(), [{String.t(), [binary()]}]) :: :ok
  def known(owner, entries) do
    labels =
      Enum.reduce(entries, %{}, fn {name, forms}, acc ->
        Enum.reduce(forms, acc, fn form, acc ->
          if is_binary(form) and byte_size(form) >= @shortest_known,
            do: Map.put_new(acc, form, name),
            else: acc
        end)
      end)

    cond do
      :ets.whereis(@known) == :undefined -> :ok
      labels == %{} -> :ets.delete(@known, owner)
      true -> :ets.insert(@known, {owner, {:binary.compile_pattern(Map.keys(labels)), labels}})
    end

    :ok
  end

  @doc "`text` with every value `known/2` was told of replaced by `#secret<name>`."
  @spec redact_known(IO.chardata()) :: IO.chardata()
  def redact_known(text) do
    case :ets.whereis(@known) do
      :undefined ->
        text

      _table ->
        case :ets.tab2list(@known) do
          [] ->
            text

          known ->
            binary = IO.chardata_to_string(text)

            Enum.reduce(known, binary, fn {_owner, {pattern, labels}}, binary ->
              replaced(binary, :binary.matches(binary, pattern), labels)
            end)
        end
    end
  end

  defp replaced(binary, [], _labels), do: binary

  defp replaced(binary, matches, labels) do
    {parts, last} =
      Enum.reduce(matches, {[], 0}, fn {at, length}, {parts, from} ->
        name = Map.fetch!(labels, binary_part(binary, at, length))
        {["#secret<#{name}>", binary_part(binary, from, at - from) | parts], at + length}
      end)

    IO.iodata_to_binary(
      Enum.reverse([binary_part(binary, last, byte_size(binary) - last) | parts])
    )
  end

  # Supervisors' reports (a child that crashed, failed to start or brought
  # its supervisor down), which Logger drops unless `handle_sasl_reports`
  # was set before it started: set here instead, the same however MWT
  # starts (`mix` starts Logger before it reads the config), as Logger
  # changes its own translator filter.
  defp supervisor_reports do
    with %{filters: filters} <- :logger.get_primary_config(),
         {{_, {fun, config}}, filters} <- List.keytake(filters, :logger_translator, 0) do
      :logger.set_primary_config(
        :filters,
        filters ++ [logger_translator: {fun, %{config | sasl: true}}]
      )
    end
  end

  @doc false
  # Debug lines in the file are MWT's own: Phoenix's and LiveView's carry
  # each request's and event's parameters, a note's text among them, and
  # reach it in development, where everything logs at debug.
  def debug_filter(%{level: :debug, meta: meta} = event, _config) do
    case meta do
      %{mfa: {module, _fun, _arity}} -> if mwt?(module), do: event, else: :stop
      _no_module -> :stop
    end
  end

  def debug_filter(event, _config), do: event

  defp mwt?(module),
    do: String.starts_with?(Atom.to_string(module), ["Elixir.MWTClient.", "Elixir.MWTClientWeb."])

  @doc """
  Tags what the calling process logs, its crash report included, with the
  identity it works for and the part of MWT it is: call it first thing in
  a process that serves one identity.
  """
  @spec tag(String.t(), atom()) :: :ok
  def tag(username, system), do: Logger.metadata(user: username, system: system)

  @doc """
  Logs `message` at `level` unless the same `key` logged in the last
  minute: for what can go wrong on every request, or every few seconds,
  where one line says it as well as a thousand. Says how many it skipped.
  """
  @spec now_and_then(term(), Logger.level(), String.t(), keyword()) :: :ok
  def now_and_then(key, level, message, metadata \\ []) do
    now = System.monotonic_time(:second)

    case said(key) do
      {at, skipped} when now - at < 60 ->
        :ets.insert(@said, {key, at, skipped + 1})
        :ok

      previous ->
        skipped =
          with {_at, skipped} when skipped > 0 <- previous,
               do: " (#{skipped} more since)",
               else: (_ -> "")

        if :ets.whereis(@said) != :undefined, do: :ets.insert(@said, {key, now, 0})
        Logger.log(level, message <> skipped, metadata)
    end
  end

  defp said(key) do
    case :ets.whereis(@said) do
      :undefined ->
        nil

      _table ->
        with [{^key, at, skipped}] <- :ets.lookup(@said, key), do: {at, skipped}, else: (_ -> nil)
    end
  end

  @doc false
  # The table `now_and_then/4` remembers in, owned by the keeper.
  def said_table, do: :ets.new(@said, [:named_table, :public, :set, write_concurrency: true])

  @doc """
  Runs a program that hands something to another and may stay with it (a
  browser, Zed), without waiting for it, and logs how it ended when that
  wasn't well: its exit status, and what it said unless `said?: false`
  (what it was given may be in it: a URL with a login's code).
  """
  @spec run_detached(String.t(), String.t(), [String.t()], keyword()) :: :ok
  def run_detached(what, program, args, opts \\ []) do
    metadata = Logger.metadata()

    {:ok, _pid} =
      Task.start(fn ->
        Logger.metadata(metadata)

        case System.cmd(program, args, stderr_to_stdout: true) do
          {_output, 0} ->
            :ok

          {output, status} ->
            said = if Keyword.get(opts, :said?, true), do: ": " <> Redact.scrub(output), else: ""
            Logger.warning("#{what} exited #{status}#{said}")
        end
      end)

    :ok
  end

  @doc """
  A page's work in the background (`start_async`) that ended without its
  result: the page shows it, the log keeps which page, which work and why,
  redacted. A cancelled one says nothing.
  """
  @spec async_exited(module(), String.t(), term()) :: :ok
  def async_exited(_view, _work, {:shutdown, :cancel}), do: :ok

  def async_exited(view, work, reason) do
    Logger.warning("#{inspect(view)}: #{work} stopped: #{Redact.words(reason)}", system: :web)
  end

  @doc """
  The line MWT starts its log with: what runs, on what, where its data is
  and how it logs, so every log says what it came from.
  """
  @spec starting() :: String.t()
  def starting do
    {family, name} = :os.type()

    os =
      case :os.version() do
        {major, minor, patch} -> "#{family}/#{name} #{major}.#{minor}.#{patch}"
        version -> "#{family}/#{name} #{inspect(version)}"
      end

    build = if System.get_env("MWT_DESKTOP_BUILD") == "true", do: "desktop", else: "development"

    "MWT #{Application.spec(:mwt_client, :vsn)} starting (#{build}, OS process #{System.pid()}): " <>
      "Erlang/OTP #{System.otp_release()}, Elixir #{System.version()}, #{os} " <>
      "#{:erlang.system_info(:system_architecture)}, #{System.schedulers_online()} schedulers; " <>
      "data in #{MWTClient.Accounts.root()}; log #{describe(settings())}"
  end

  @doc "The settings in a few words: `\"info, 30 days, at most 50 MB\"`."
  @spec describe(settings()) :: String.t()
  def describe(settings) do
    days = if settings.days, do: "#{settings.days} days", else: "no age limit"
    "#{settings.level}, #{days}, at most #{settings.mb} MB"
  end

  @doc "The settings the log is written with, its defaults with what was changed."
  @spec settings() :: settings()
  def settings do
    case Preferences.from_file() do
      %{@preference => stored} when is_map(stored) -> merge(stored)
      _none -> @defaults
    end
  end

  @doc "The settings a new MWT starts with."
  @spec defaults() :: settings()
  def defaults, do: @defaults

  @doc "Every level, from the fewest lines to the most."
  @spec levels() :: [String.t()]
  def levels, do: @levels

  @doc """
  Changes the settings with `attrs`, from a form (string keys and values)
  or code, and applies them at once. `days` left empty or `"off"` is no
  age limit. A value out of its range comes back as an error, by field,
  and changes nothing.
  """
  @spec put_settings(map()) :: {:ok, settings()} | {:error, [{atom(), String.t()}]}
  def put_settings(attrs) when is_map(attrs) do
    {settings, errors} =
      Enum.reduce([:level, :days, :mb], {settings(), []}, fn field, {settings, errors} ->
        case fetch(attrs, field) do
          :error ->
            {settings, errors}

          {:ok, value} ->
            case value(field, value) do
              {:ok, value} -> {Map.put(settings, field, value), errors}
              {:error, message} -> {settings, [{field, message} | errors]}
            end
        end
      end)

    if errors == [] do
      :ok = keep(settings)
      {:ok, settings}
    else
      {:error, Enum.reverse(errors)}
    end
  end

  @doc "Puts the settings back to their defaults."
  @spec reset_settings() :: :ok
  def reset_settings, do: keep(@defaults)

  defp keep(settings) do
    before = settings()

    :ok =
      if settings == @defaults,
        do: Preferences.delete(@preference),
        else:
          Preferences.put(@preference, Map.new(settings, fn {k, v} -> {Atom.to_string(k), v} end))

    # Said while the louder of the two settings applies, so the file keeps it.
    said = fn ->
      if settings != before do
        Logger.info("log settings changed: #{describe(settings)} (were #{describe(before)})",
          system: :app
        )
      end
    end

    if settings.level == "warning", do: said.()
    apply_settings(settings)
    if settings.level != "warning", do: said.()

    MWTClient.LogFile.Keeper.keep()
    :ok
  end

  defp apply_settings(settings) do
    _ = :logger.update_handler_config(@handler, :config, rotation(settings))
    _ = :logger.update_handler_config(@handler, :level, handler_level(settings))
    app_level(settings)
  end

  # Problems only: the file's handler drops the rest, the console keeps it.
  defp handler_level(%{level: "warning"}), do: :warning
  defp handler_level(_settings), do: :all

  # MWT's own modules only: Phoenix's and LiveView's debug lines carry the
  # parameters of each event, a note's text among them.
  defp app_level(%{level: "debug"}), do: Logger.put_application_level(:mwt_client, :debug)
  defp app_level(_settings), do: Logger.delete_application_level(:mwt_client)

  @doc """
  How Erlang's handler archives the file for these settings: a file of a
  fifth of the room, from 1 to 10 MB, and enough archives that `days` and
  `mb` are what removes them (`MWTClient.LogFile.Keeper`), with a bound
  for while it isn't running.
  """
  @spec rotation(settings()) :: %{max_no_bytes: pos_integer(), max_no_files: pos_integer()}
  def rotation(settings) do
    file = (settings.mb * @mb) |> div(5) |> max(@mb) |> min(@largest_file)
    # Archives compress to about a tenth.
    archives = div(settings.mb * @mb, file) * 10 + (settings.days || 0)
    %{max_no_bytes: file, max_no_files: min(archives, 1000)}
  end

  @doc "The log's files: the one being written first, then its archives, newest first."
  @spec files() :: [file()]
  def files do
    dir = dir()

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.flat_map(fn name ->
          with {:ok, archive} <- archive(name),
               {:ok, record} <- :file.read_file_info(Path.join(dir, name), [:raw, time: :posix]),
               info = File.Stat.from_record(record) do
            [
              %{
                name: name,
                path: Path.join(dir, name),
                bytes: info.size,
                at: DateTime.from_unix!(info.mtime),
                archive: archive
              }
            ]
          else
            _ -> []
          end
        end)
        |> Enum.sort_by(&(&1.archive || -1))

      {:error, _reason} ->
        []
    end
  end

  defp archive("mwt.log"), do: {:ok, nil}

  defp archive("mwt.log." <> rest) do
    case Integer.parse(rest) do
      {n, ""} -> {:ok, n}
      {n, ".gz"} -> {:ok, n}
      _other -> :error
    end
  end

  defp archive(_name), do: :error

  @doc """
  What the log takes: its bytes on disk, how many files, and the time of
  its first line, `nil` for a log with none.
  """
  @spec usage() :: %{
          bytes: non_neg_integer(),
          files: non_neg_integer(),
          since: DateTime.t() | nil
        }
  def usage do
    files = files()

    %{
      bytes: files |> Enum.map(& &1.bytes) |> Enum.sum(),
      files: length(files),
      since: files |> List.last() |> first_at()
    }
  end

  @doc "The time of a file's first line, compressed or not; `nil` when it has none."
  @spec first_at(file() | nil) :: DateTime.t() | nil
  def first_at(nil), do: nil

  def first_at(%{path: path}) do
    modes =
      if String.ends_with?(path, ".gz"),
        do: [:read, :binary, :compressed],
        else: [:read, :binary, :raw]

    case :file.open(path, modes) do
      {:ok, io} ->
        line = :file.read_line(io)
        :ok = :file.close(io)

        with {:ok, line} <- line, %{at: at} <- entry_start(line), do: at, else: (_ -> nil)

      {:error, _reason} ->
        nil
    end
  end

  @doc """
  Archives the file being written now: Erlang's handler does it, as it does
  past the file's size, so the two never cross.
  """
  @spec rotate() :: :ok
  def rotate, do: with_rotation(%{max_no_bytes: 1})

  @doc """
  Removes the whole log, archives and all, and starts it again with a line
  saying so.
  """
  @spec clear() :: :ok
  def clear do
    :ok = with_rotation(%{max_no_bytes: 1, max_no_files: 0})
    Logger.info("log cleared", system: :app)
    :ok
  end

  # The handler archives (and with no archives kept, removes) a file larger
  # than its size when its settings change; the second change puts them
  # back. Its sync waits for both.
  defp with_rotation(config) do
    case :logger.update_handler_config(@handler, :config, config) do
      :ok ->
        _ = :logger.update_handler_config(@handler, :config, rotation(settings()))
        _ = :logger_std_h.filesync(@handler)
        :ok

      {:error, _not_installed} ->
        :ok
    end
  end

  @doc """
  The latest problems (warnings and errors) in the file being written, or
  in the file at `path`, newest first: what a look at the log starts with.
  """
  @spec problems(pos_integer(), Path.t()) :: [entry()]
  def problems(limit \\ 20, path \\ path()) do
    path
    |> tail()
    |> entries()
    |> Enum.filter(&(&1.level in @problems))
    |> Enum.take(-limit)
    |> Enum.reverse()
  end

  # Whole lines only: read from the byte before, a stretch starts after
  # the first line break in it, so never in the middle of a line, where a
  # message's text could read as an entry's start.
  defp tail(path) do
    with {:ok, io} <- :file.open(path, [:read, :binary, :raw]),
         {:ok, size} <- :file.position(io, :eof) do
      from = max(size - @tail - 1, 0)

      data =
        case :file.pread(io, from, size - from) do
          {:ok, data} when from > 0 ->
            case :binary.split(data, "\n") do
              [_partial, rest] -> rest
              [_partial] -> ""
            end

          {:ok, data} ->
            data

          _eof ->
            ""
        end

      :ok = :file.close(io)
      data
    else
      _ -> ""
    end
  end

  @doc """
  The entries in a stretch of the log, in order; lines before the first one
  go. An entry starts at a line's first character, its time and level
  there; the lines of its message after the first are indented
  (`MWTClient.LogFile.Formatter`), and come in `more` without it.
  """
  @spec entries(binary()) :: [entry()]
  def entries(text) do
    text
    |> String.split("\n")
    |> Enum.reduce([], fn line, acc ->
      case {entry_start(line), acc} do
        {%{} = entry, acc} -> [entry | acc]
        {nil, []} -> acc
        {nil, [entry | rest]} when line == "" -> [entry | rest]
        {nil, [entry | rest]} -> [%{entry | more: [unindented(line) | entry.more]} | rest]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(&%{&1 | more: &1.more |> Enum.take(200) |> Enum.reverse()})
  end

  defp unindented("  " <> line), do: line
  defp unindented(line), do: line

  @start ~r/^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}) (.*?)\[(debug|info|notice|warning|error|critical|alert|emergency)\] (.*)$/

  defp entry_start(line) do
    with [_, at, metadata, level, message] <- Regex.run(@start, String.trim_trailing(line)),
         {:ok, naive} <- NaiveDateTime.from_iso8601(at) do
      %{
        at: DateTime.from_naive!(naive, "Etc/UTC"),
        level: level,
        metadata: metadata(metadata),
        message: message,
        more: []
      }
    else
      _ -> nil
    end
  end

  defp metadata(text) do
    text
    |> String.split(" ", trim: true)
    |> Enum.flat_map(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [key, value] -> [{key, value}]
        _other -> []
      end
    end)
    |> Map.new()
  end

  defp merge(stored) do
    Enum.reduce([:level, :days, :mb], @defaults, fn field, settings ->
      with {:ok, value} <- Map.fetch(stored, Atom.to_string(field)),
           {:ok, value} <- value(field, value) do
        Map.put(settings, field, value)
      else
        _ -> settings
      end
    end)
  end

  defp fetch(attrs, field) do
    case Map.fetch(attrs, field) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(attrs, Atom.to_string(field))
    end
  end

  defp value(:level, level) when level in @levels, do: {:ok, level}
  defp value(:level, _level), do: {:error, "must be one of #{Enum.join(@levels, ", ")}"}
  defp value(:days, value) when value in [nil, false, "", "off"], do: {:ok, nil}

  defp value(:mb, value) when value in [nil, false, "", "off"],
    do: {:error, "the log needs a limit"}

  defp value(field, value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> value(field, number)
      _other -> {:error, "must be a whole number"}
    end
  end

  defp value(field, value) when is_integer(value) do
    first..last//_ = Map.fetch!(@limits, field)

    if value in Map.fetch!(@limits, field),
      do: {:ok, value},
      else: {:error, "must be from #{first} to #{last}"}
  end

  defp value(_field, _value), do: {:error, "must be a whole number"}

  defp private_directory(path) do
    if match?({:unix, _}, :os.type()), do: File.chmod(path, 0o700), else: :ok
  end

  defp private_file(path) do
    if match?({:unix, _}, :os.type()), do: File.chmod(path, 0o600), else: :ok
  end
end
