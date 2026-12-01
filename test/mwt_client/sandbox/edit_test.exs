defmodule MWTClient.Sandbox.EditTest do
  @moduledoc """
  A change an agent proposes to what you have, read as you review it:
  what it may change, and how each field's change is shown.
  """
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox.{Credential, Edit, FormFields, Grant, Network}

  doctest Edit

  test "only what you own and an agent may change takes a change" do
    assert Edit.thing(%Credential{id: "gh", name: "GitHub"}) == :credential
    assert Edit.thing(%Grant{id: "c", name: "c", kind: :command}) == :command_action
    assert Edit.thing(%Grant{id: "r", name: "r", kind: :request}) == :request_action
    assert Edit.thing(Network.internet()) == nil
    assert Edit.thing(%Grant{id: "agent-commands", name: "x", kind: :agent_commands}) == nil
  end

  test "a change compares the fields its form shows, and nothing else" do
    network = %Network{id: "s", name: "Staging", destinations: ["db:5432"]}
    before = FormFields.current(network)

    assert Edit.changes(:network, before, %{before | "destinations" => "db:5432\nweb:443"}) == [
             %{
               field: "destinations",
               label: "Destinations",
               before: "db:5432",
               after: "db:5432\nweb:443"
             }
           ]

    # A field the thing doesn't have, or the same text padded, changes nothing.
    assert Edit.changes(:network, before, Map.put(before, "hosts", "a.example")) == []
    assert Edit.changes(:network, before, %{before | "name" => " Staging "}) == []
  end

  test "a script of several lines shows the lines it takes out and puts in" do
    change = %{
      field: "script",
      before: "set -e\ngh pr list",
      after: "set -e\ngh pr list --json url"
    }

    assert Edit.diff(change) ==
             {:lines, [eq: "set -e", del: "gh pr list", ins: "gh pr list --json url"]}
  end
end
