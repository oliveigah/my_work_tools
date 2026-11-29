defmodule MWTClient.SealedTest do
  use ExUnit.Case, async: true

  alias MWTClient.Sealed

  test "a request travels sealed, its tag beside it, and opens as it was" do
    request = {:save, 7, %{body: "what the note says"}}
    message = Sealed.message(request)

    assert inspect(message) == "{:sealed, :save, #sealed}"
    assert {:sealed, :save, sealed} = message
    assert Sealed.open(sealed) == request
    assert {:sealed, :running, _} = Sealed.message(:running)
  end

  test "a library's request, and its failure, print without what it carried" do
    text = "a note's secret text"
    message = Sealed.message({:save, 1, %{body: text}})

    refute inspect({:timeout, {GenServer, :call, [:library, message, 5000]}}) =~ text
  end
end
