defmodule MWTClient.LogFile.Formatter do
  @moduledoc """
  Formats a log event as the formatter it wraps does, then writes
  `#secret<name>` wherever a value MWT knows for a secret shows in the
  line (`MWTClient.LogFile.known/2`): in a message, a crash report, its
  metadata, anywhere.
  """

  @doc "Wraps a formatter, `{module, config}`, as `:logger` takes one."
  @spec new({module(), term()}) :: {module(), {module(), term()}}
  def new({_module, _config} = inner), do: {__MODULE__, inner}

  @doc false
  def format(event, {module, config}),
    do: event |> module.format(config) |> MWTClient.LogFile.redact_known()

  @doc false
  def check_config({module, config}) do
    if function_exported?(module, :check_config, 1), do: module.check_config(config), else: :ok
  end
end
