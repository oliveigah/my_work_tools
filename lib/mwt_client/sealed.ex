defmodule MWTClient.Sealed do
  @moduledoc """
  Content on its way from one process to another, kept out of the
  message: a note on its way to be saved, a request to send, what to
  encrypt.

  A message is printed when the process it was sent to crashes (its last
  message), and again when its caller does (the call that failed). The log
  file redacts both (`MWTClient.LogFile.Redact`), but what was never in the
  message can't be printed anywhere: a sealed value travels inside a
  function, which prints as `#sealed`, and only the process that receives
  it opens it.

  A whole request travels as `{:sealed, tag, sealed}`, so what a process
  was asked (`:save`, `:start`) still shows: `message/1` makes one, and the
  receiving process opens it with one clause first in its `handle_call/3`
  or `handle_cast/2`:

      def handle_call({:sealed, _tag, sealed}, from, state),
        do: handle_call(Sealed.open(sealed), from, state)
  """

  @enforce_keys [:open]
  defstruct [:open]

  @opaque t :: %__MODULE__{open: (-> term())}

  defimpl Inspect do
    def inspect(_sealed, _opts), do: "#sealed"
  end

  @doc "Seals `value`."
  @spec seal(term()) :: t()
  def seal(value), do: %__MODULE__{open: fn -> value end}

  @doc "What `seal/1` sealed."
  @spec open(t()) :: term()
  def open(%__MODULE__{open: open}), do: open.()

  @doc """
  A request sealed whole, its tag (the first element of a tuple, or an
  atom alone) kept beside it.
  """
  @spec message(tuple() | atom()) :: {:sealed, atom(), t()}
  def message(request) when is_tuple(request) and is_atom(elem(request, 0)),
    do: {:sealed, elem(request, 0), seal(request)}

  def message(request) when is_atom(request), do: {:sealed, request, seal(request)}
end
