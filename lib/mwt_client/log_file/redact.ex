defmodule MWTClient.LogFile.Redact do
  @moduledoc """
  Keeps what a process held out of the crash and supervisor reports the log
  file gets, and keeps what they say about where and why.

  Erlang's reports carry data: a server's last message (a password on its
  way to unlock), the arguments a child was started with (an identity's
  vault key), a task's arguments, the arguments of the function a crash
  stopped in, the term a `MatchError` didn't match. Each reaches the log
  through `Logger.Translator`, which this translator runs before, on the
  same report with that data replaced by its shape (`shape/1`): atoms,
  numbers, pids and modules stay, so a line still says
  `{:unlock, #hidden<7 bytes>}`, and every binary, charlist and deep part is
  hidden.

  Reports it doesn't know go on to `Logger.Translator` as they are: their
  data is a `Logger` call's own, which keeps secrets out itself.
  """

  alias MWTClient.LogFile
  alias MWTClient.LogFile.Hidden

  @translator Logger.Translator

  # Erlang's own error reasons that carry a term, which Elixir prints
  # through the exception it makes of each (MatchError, CaseClauseError…).
  @erlang_with_term ~w(badmatch case_clause try_clause badmap badkey badfun badarity
                       bad_return_value bad_return bad_call bad_cast)a

  # Keyword keys whose values say which identity or thing, never a secret.
  @shown_keys [:username, :name, :id, :purpose, :kind]

  @depth 4
  @items 8
  # The most of one text an error keeps.
  @text 400

  @doc "Installs the translator ahead of Elixir's own."
  @spec install() :: :ok
  def install, do: Logger.add_translator({__MODULE__, :translate})

  @doc false
  def translate(min_level, level, kind, message) do
    case redact(message) do
      :none -> :none
      redacted -> @translator.translate(min_level, level, kind, redacted)
    end
  rescue
    error ->
      # Never let the unredacted report through because this failed.
      {:ok, ["A crash report wasn't kept: redacting it failed with ", inspect(error.__struct__)]}
  end

  defp redact({:logger, %{label: {:gen_server, :terminate}} = report}) do
    {:logger,
     %{
       report
       | last_message: shape(report.last_message),
         state: shape(report.state),
         reason: reason(report.reason),
         client_info: client_info(report.client_info)
     }}
  end

  defp redact({:logger, %{label: {:gen_statem, :terminate}} = report}) do
    report =
      report
      |> Map.update(:queue, [], &shape/1)
      |> Map.update(:postponed, [], &shape/1)
      |> Map.update(:state, nil, &shape/1)
      |> Map.update(:reason, nil, &reason/1)
      |> Map.update(:client_info, :undefined, &client_info/1)

    {:logger, report}
  end

  defp redact({:logger, %{label: {:gen_event, :terminate}} = report}) do
    report =
      report
      |> Map.update(:last_message, nil, &shape/1)
      |> Map.update(:state, nil, &shape/1)
      |> Map.update(:reason, nil, &reason/1)

    {:logger, report}
  end

  defp redact({{:proc_lib, :crash}, [crashed, linked]}) when is_list(crashed) do
    crashed =
      Enum.map(crashed, fn
        {:error_info, {kind, reason, stack}} ->
          {:error_info, {kind, reason(reason), stack(stack)}}

        {:initial_call, {mod, fun, args}} when is_list(args) ->
          {:initial_call, {mod, fun, length(args)}}

        {:messages, messages} ->
          {:messages, shape(messages)}

        {:dictionary, dictionary} ->
          {:dictionary, dictionary(dictionary)}

        other ->
          other
      end)

    {{:proc_lib, :crash}, [crashed, linked]}
  end

  defp redact({{:supervisor, kind}, report}) when is_list(report) and kind != :progress do
    report =
      Enum.map(report, fn
        {:reason, reason} -> {:reason, reason(reason)}
        {:offender, offender} when is_list(offender) -> {:offender, offender(offender)}
        other -> other
      end)

    {{:supervisor, kind}, report}
  end

  defp redact({{Task.Supervisor, :terminating}, %{args: args, reason: reason} = report}) do
    {{Task.Supervisor, :terminating}, %{report | args: shape(args), reason: reason(reason)}}
  end

  defp redact(_message), do: :none

  defp offender(offender) do
    Enum.map(offender, fn
      {key, {mod, fun, args}} when key in [:mfargs, :mfa] and is_list(args) ->
        {key, {mod, fun, shape(args)}}

      other ->
        other
    end)
  end

  # The process dictionary keeps Logger's metadata, which the translator
  # reads back: it stays, the rest is shaped.
  defp dictionary(dictionary) when is_list(dictionary) do
    Enum.map(dictionary, fn
      {:"$logger_metadata$", _} = metadata -> metadata
      {:"$ancestors", _} = ancestors -> ancestors
      {:"$callers", _} = callers -> callers
      {:"$initial_call", _} = initial -> initial
      {:logger_enabled, _} = enabled -> enabled
      {key, value} -> {key, shape(value)}
      other -> shape(other)
    end)
  end

  defp dictionary(other), do: shape(other)

  defp client_info({pid, {name, stack}}) when is_list(stack), do: {pid, {name, stack(stack)}}
  defp client_info(other), do: other

  @doc """
  A reason in words for a log line, readable (`reason/1`):
  `{:error, "database is locked"}` as it is, a password or a body in it
  hidden.
  """
  @spec words(term()) :: String.t()
  def words(reason), do: inspect(reason(reason), limit: 20, printable_limit: @text + 40)

  @doc """
  Text from another program (git, ssh) for a log line: the credentials a
  URL can carry (`https://user:token@host`) taken out, on one line, cut
  short.
  """
  @spec scrub(String.t()) :: String.t()
  def scrub(text) when is_binary(text) do
    text
    |> String.replace(~r{://[^/@\s]+@}, "://")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, @text)
  end

  @doc """
  What crashed, where, and what it said, for a log line: the exception, the
  frame it stopped in, and its message once the data it carries is hidden
  (`reason/1`).
  `"MatchError in MWTClient.Notes.save/2 (lib/mwt_client/notes.ex:40): no match of right hand side value: {:error, \"database is locked\"}"`.
  """
  @spec crash(:error | :exit | :throw, term(), Exception.stacktrace()) :: String.t()
  def crash(kind, reason, stack) do
    {what, said} =
      case Exception.normalize(kind, reason, stack) do
        %{__exception__: true, __struct__: struct} = exception ->
          {inspect(struct), message(exception(exception))}

        other when kind == :exit ->
          {"exit", words(other)}

        other ->
          {"throw", words(other)}
      end

    where =
      case stack do
        [frame | _] -> " in " <> frame(frame)
        _none -> ""
      end

    "#{what}#{where}: #{said}"
  end

  # On one line, as a log line is.
  defp message(exception) do
    exception
    |> Exception.message()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, @text)
  rescue
    _cant -> inspect(exception, limit: 20, printable_limit: @text)
  end

  defp frame({mod, fun, args, location}),
    do:
      Exception.format_mfa(mod, fun, if(is_list(args), do: length(args), else: args)) <>
        where(location)

  defp frame({fun, args, location}),
    do:
      Exception.format_fa(fun, if(is_list(args), do: length(args), else: args)) <> where(location)

  defp frame(_other), do: "?"

  defp where(location) do
    case {location[:file], location[:line]} do
      {nil, _} -> ""
      {file, nil} -> " (#{file})"
      {file, line} -> " (#{file}:#{line})"
    end
  end

  @doc """
  An exit reason, readable: what an error says stays, its text included,
  as long as it is text (cut past a few hundred characters). Hidden: the
  arguments in its stacktrace, the message of a call that timed out, the
  term a match failed on unless it is an error itself, anything under a
  name such as `password`, `token`, `key` or `body`, and bytes that aren't
  text (a key, something compressed).
  """
  @spec reason(term()) :: term()
  def reason(reason), do: reason(reason, @depth + 2)

  defp reason({%{__exception__: true} = exception, stack}, _depth) when is_list(stack),
    do: {exception(exception), stack(stack)}

  # `{:timeout, {GenServer, :call, [server, message, timeout]}}`
  defp reason({why, {mod, fun, args}}, depth)
       when is_atom(mod) and is_atom(fun) and is_list(args),
       do: {reason(why, depth - 1), {mod, fun, shape(args)}}

  defp reason({why, term}, _depth) when why in @erlang_with_term, do: {why, shape(term)}

  defp reason({why, term, more}, _depth) when why in @erlang_with_term,
    do: {why, shape(term), shape(more)}

  defp reason({why, [_ | _] = stack}, depth) do
    if stacktrace?(stack),
      do: {reason(why, depth - 1), stack(stack)},
      else: readable({why, stack}, depth)
  end

  defp reason(other, depth), do: readable(other, depth)

  # Readable, as an error is: text stays, data under a secret's name and
  # bytes that aren't text don't.
  defp readable(term, _depth)
       when is_atom(term) or is_number(term) or is_pid(term) or is_reference(term) or
              is_port(term) or is_function(term),
       do: term

  defp readable(%Hidden{} = hidden, _depth), do: hidden
  defp readable(binary, _depth) when is_binary(binary), do: text(binary)
  defp readable(bits, _depth) when is_bitstring(bits), do: hidden(bit_size(bits), "bits")
  defp readable(_term, depth) when depth <= 0, do: %Hidden{about: "…"}
  defp readable(%{__exception__: true} = exception, _depth), do: exception(exception)

  defp readable({key, value}, depth) when is_atom(key) or is_binary(key) do
    if secret?(key),
      do: {readable(key, depth), conceal(value)},
      else: {readable(key, depth - 1), readable(value, depth - 1)}
  end

  defp readable({mod, fun, args}, _depth) when is_atom(mod) and is_atom(fun) and is_list(args),
    do: {mod, fun, shape(args)}

  defp readable(tuple, depth) when is_tuple(tuple) do
    if tuple_size(tuple) > @items * 2,
      do: hidden(tuple_size(tuple), "elements"),
      else: tuple |> Tuple.to_list() |> Enum.map(&readable(&1, depth - 1)) |> List.to_tuple()
  end

  defp readable([], _depth), do: []

  defp readable(list, depth) when is_list(list) do
    cond do
      not proper?(list) ->
        %Hidden{about: "improper list"}

      List.ascii_printable?(list) ->
        list |> List.to_string() |> text() |> String.to_charlist()

      true ->
        {kept, rest} = Enum.split(list, @items * 2)
        kept = Enum.map(kept, &readable(&1, depth - 1))
        if rest == [], do: kept, else: kept ++ [hidden(length(rest), "more")]
    end
  end

  defp readable(%{__struct__: struct} = data, depth) when is_atom(struct) do
    data
    |> Map.from_struct()
    |> Map.new(fn {key, value} -> readable({key, value}, depth) end)
    |> Map.put(:__struct__, struct)
  end

  defp readable(map, depth) when is_map(map) do
    {kept, rest} = map |> Enum.sort_by(fn {key, _} -> key end) |> Enum.split(@items * 2)

    kept =
      Map.new(kept, fn
        {key, value} when is_atom(key) or is_binary(key) -> readable({key, value}, depth)
        {key, value} -> {shape(key, depth - 1), readable(value, depth - 1)}
      end)

    if rest == [], do: kept, else: Map.put(kept, :"…", hidden(length(rest), "more"))
  end

  defp readable(_other, _depth), do: %Hidden{about: "…"}

  # Text as it is, cut past `@text` bytes; bytes that aren't text, hidden.
  defp text(binary) do
    if String.printable?(binary) do
      text = LogFile.redact_known(binary)

      if byte_size(text) <= @text,
        do: text,
        else: String.slice(text, 0, @text) <> "… (#{byte_size(text)} bytes)"
    else
      hidden(byte_size(binary), "bytes")
    end
  end

  # A value under a secret's name: hidden whatever it is.
  defp conceal(value) when is_binary(value), do: hidden(byte_size(value), "bytes")
  defp conceal(nil), do: nil
  defp conceal(value) when is_boolean(value) or is_number(value), do: value
  defp conceal(_value), do: %Hidden{about: "…"}

  @secret ~r/pass(word|phrase)?|secret|token|api.?key|private|credential|cookie|authori[sz]ation|bearer|session|signature|\A(key|keys|value|values|body|data|content|text|plain|plaintext|attrs|elements|script|input)\z/i

  defp secret?(key) when is_atom(key), do: secret?(Atom.to_string(key))
  defp secret?(key) when is_binary(key), do: Regex.match?(@secret, key)

  # An exception's own fields say what went wrong and stay readable; those
  # that carry the data it failed on are shaped, an error among them kept
  # readable. A FunctionClauseError keeps the arguments only once blamed,
  # which the translator doesn't do: they go all the same.
  @data_fields [:term, :args, :data, :body, :value, :values, :input, :params, :plug_status]

  defp exception(%FunctionClauseError{} = error), do: %{error | args: nil}

  defp exception(%ErlangError{original: original} = error),
    do: %{error | original: reason(original)}

  defp exception(%{__struct__: struct} = error) do
    error
    |> Map.from_struct()
    |> Map.new(fn
      {key, value} when key in @data_fields -> {key, shape(value)}
      {key, value} when is_binary(value) -> {key, text(value)}
      {key, value} -> {key, readable(value, @depth)}
    end)
    |> Map.put(:__struct__, struct)
  end

  @doc "A stacktrace with each frame's arguments, which a crash may keep, cut to their count."
  @spec stack(term()) :: term()
  def stack(stack) when is_list(stack) do
    Enum.map(stack, fn
      {mod, fun, args, location} when is_list(args) -> {mod, fun, length(args), location}
      {fun, args, location} when is_list(args) -> {fun, length(args), location}
      frame -> frame
    end)
  end

  def stack(other), do: other

  defp stacktrace?(stack) do
    Enum.all?(stack, fn
      {_mod, _fun, _arity_or_args, location} when is_list(location) -> true
      {_fun, _arity_or_args, location} when is_list(location) -> true
      _other -> false
    end)
  end

  @doc """
  A term's shape: atoms, numbers, booleans, pids, references, ports and
  functions as they are; every binary and charlist hidden with its size;
  lists, tuples, maps and structs walked a few levels down, with what is
  deeper or longer hidden too. A keyword's `:username`, `:name`, `:id`,
  `:purpose` and `:kind` say which, so they stay.
  """
  @spec shape(term()) :: term()
  def shape(term), do: shape(term, @depth)

  defp shape(term, _depth)
       when is_atom(term) or is_number(term) or is_pid(term) or is_reference(term) or
              is_port(term) or is_function(term),
       do: term

  defp shape(%Hidden{} = hidden, _depth), do: hidden
  # An error in the data says what failed: readable.
  defp shape(%{__exception__: true} = exception, _depth), do: exception(exception)
  defp shape({:error, reason}, depth), do: {:error, readable(reason, depth)}
  defp shape("", _depth), do: ""
  defp shape(binary, _depth) when is_binary(binary), do: hidden(byte_size(binary), "bytes")
  defp shape(bits, _depth) when is_bitstring(bits), do: hidden(bit_size(bits), "bits")
  defp shape(_term, 0), do: %Hidden{about: "…"}
  defp shape([], _depth), do: []

  defp shape(list, depth) when is_list(list) do
    cond do
      not proper?(list) -> %Hidden{about: "improper list"}
      List.ascii_printable?(list) -> hidden(length(list), "characters")
      true -> shape_list(list, depth)
    end
  end

  defp shape(tuple, depth) when is_tuple(tuple) do
    if tuple_size(tuple) > @items * 2 do
      hidden(tuple_size(tuple), "elements")
    else
      tuple |> Tuple.to_list() |> Enum.map(&shape(&1, depth - 1)) |> List.to_tuple()
    end
  end

  # Every field stays, so the struct's own Inspect finds them; one that
  # can't print a shaped value falls back to printing it as a map.
  defp shape(%{__struct__: struct} = data, depth) when is_atom(struct),
    do:
      Map.new(Map.from_struct(data), fn {key, value} -> {key, shape(value, depth - 1)} end)
      |> Map.put(:__struct__, struct)

  defp shape(map, depth) when is_map(map), do: shape_map(map, depth)
  defp shape(_other, _depth), do: %Hidden{about: "…"}

  defp shape_list(list, depth) do
    {kept, rest} = Enum.split(list, @items)

    kept =
      Enum.map(kept, fn
        {key, value} when key in @shown_keys and (is_binary(value) or is_atom(value)) ->
          {key, value}

        {key, value} when is_atom(key) ->
          {key, shape(value, depth - 1)}

        item ->
          shape(item, depth - 1)
      end)

    if rest == [], do: kept, else: kept ++ [hidden(length(rest), "more")]
  end

  defp shape_map(map, depth) do
    {kept, rest} = map |> Enum.sort_by(fn {key, _} -> key end) |> Enum.split(@items)
    kept = Map.new(kept, fn {key, value} -> {shape(key, depth - 1), shape(value, depth - 1)} end)
    if rest == [], do: kept, else: Map.put(kept, :"…", hidden(length(rest), "more"))
  end

  defp hidden(count, unit), do: %Hidden{about: "#{count} #{unit}"}

  defp proper?([]), do: true
  defp proper?([_ | tail]), do: proper?(tail)
  defp proper?(_tail), do: false
end
