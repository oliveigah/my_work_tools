defmodule MWTClient.LogFile.Hidden do
  @moduledoc """
  What stands in for a value the log doesn't keep
  (`MWTClient.LogFile.Redact.shape/1`): it prints as `#hidden<7 bytes>`.
  """

  defstruct [:about]

  @type t :: %__MODULE__{about: String.t()}

  defimpl Inspect do
    def inspect(%{about: about}, _opts), do: "#hidden<#{about}>"
  end
end
