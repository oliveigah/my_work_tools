defmodule MWTClient.Sandbox.LogRedactionTest do
  @moduledoc """
  A credential's value, once the sandbox holds it, never shows in MWT's
  log: wherever it would, its name does (`MWTClient.LogFile.known/2`).
  """
  use ExUnit.Case, async: true

  alias MWTClient.LogFile
  alias MWTClient.Sandbox
  alias MWTClient.Vault.Store
  alias MWTClient.VaultHelpers

  test "a credential's value is written as its name, as soon as it is set, until the identity locks" do
    %{username: username} = VaultHelpers.unlocked_identity()
    value = "synthetic-credential-#{System.unique_integer([:positive])}"
    line = ~s(GET https://api.example.test/?key=#{value} failed: {:error, "bad token #{value}"})

    refute LogFile.redact_known(line) =~ "#secret<Log credential>"

    {:ok, _grant} =
      Sandbox.create_grant(username, %{
        "kind" => "token",
        "name" => "Log credential",
        "purpose" => "Kept out of the log",
        "hosts" => "api.example.test",
        "env" => "LOG_TOKEN",
        "value" => value
      })

    redacted = LogFile.redact_known(line)
    refute redacted =~ value
    assert redacted =~ "key=#secret<Log credential> failed"
    assert redacted =~ ~s("bad token #secret<Log credential>")

    # Quoted in JSON, as a service would quote it back.
    refute LogFile.redact_known(Jason.encode!(%{"token" => value <> "\n"})) =~ value

    :ok = Store.close(username)
    assert LogFile.redact_known(line) == line
  end
end
