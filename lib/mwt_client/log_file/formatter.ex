defmodule MWTClient.LogFile.Formatter do
  @moduledoc """
  Formats a log event as the formatter it wraps does, then writes
  `#secret<name>` wherever a value MWT knows for a secret shows in the
  line (`MWTClient.LogFile.known/2`): in a message, a crash report, its
  metadata, anywhere.

  For the file (`indent: true`), every line of an event after its first is
  indented by two spaces. An entry starts at the first character of a
  line (`MWTClient.LogFile.entries/1`), so no text in a message, a crash
  report or a program's output, can read as an entry of its own. A
  carriage return ends a line there too, as editors take it.
  """

  @indent "  "

  @doc """
  Wraps a formatter, `{module, config}`, as `:logger` takes one. Options:
  `indent: true` indents the lines of an event after its first.
  """
  @spec new({module(), term()}, keyword()) :: {module(), map()}
  def new({_module, _config} = inner, opts \\ []),
    do: {__MODULE__, %{inner: inner, indent: Keyword.get(opts, :indent, false)}}

  @doc false
  def format(event, %{inner: inner, indent: true}),
    do: event |> format(inner) |> indented()

  def format(event, %{inner: inner}), do: format(event, inner)

  def format(event, {module, config}),
    do: event |> module.format(config) |> unicode() |> MWTClient.LogFile.redact_known()

  # The line as text, whatever a message held: a byte that isn't UTF-8
  # written as U+FFFD. Nothing after fails on it, and the handler writes
  # it: a formatter that fails has it write the event raw, its secrets
  # with it, and one that returns what isn't Unicode, nothing of it.
  defp unicode(text) do
    case :unicode.characters_to_binary(text) do
      binary when is_binary(binary) ->
        binary

      _not_unicode ->
        text |> bytes() |> IO.iodata_to_binary() |> String.replace_invalid()
    end
  end

  defp bytes(binary) when is_binary(binary), do: binary
  defp bytes([head | tail]), do: [bytes(head) | bytes(tail)]
  defp bytes([]), do: []

  defp bytes(char) when char in 0..0x10FFFF and char not in 0xD800..0xDFFF,
    do: <<char::utf8>>

  defp bytes(_not_a_character), do: "\uFFFD"

  # One entry: its first line as written, every other indented, and one
  # line break at its end. Indented once the secrets are out, so one
  # holding a line break is still found whole.
  defp indented(text) do
    body = String.replace(text, ~r/[\r\n]+\z/, "")

    case :binary.match(body, ["\n", "\r"]) do
      :nomatch ->
        text

      _break ->
        [first | rest] = String.split(body, ~r/\r\n|\r|\n/)
        Enum.join([first | Enum.map(rest, &(@indent <> &1))], "\n") <> "\n"
    end
  end

  @doc false
  def check_config(%{inner: inner}), do: check_config(inner)

  def check_config({module, config}) do
    if function_exported?(module, :check_config, 1), do: module.check_config(config), else: :ok
  end
end
