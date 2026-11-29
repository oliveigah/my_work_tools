defmodule MWTClient.Sandbox.AgentsTest do
  @moduledoc """
  What every agent MWT supports gets, the same parts for each: each a
  module of `MWTClient.Sandbox.Agents.Agent`, each part said there, and
  each applied by the VM from the manifest. How the boot script applies a
  step is in `instructions_test.exs`; how `mwt` tells each agent apart, in
  `channel_test.exs`.
  """
  use ExUnit.Case, async: true

  alias MWTClient.Sandbox.{Agents, Firewall}
  alias MWTClient.Sandbox.Agents.Agent

  doctest Agents

  test "every part is a callback every agent implements, and every callback is a part" do
    callbacks = Agent.behaviour_info(:callbacks) |> Keyword.keys() |> Enum.sort()
    assert callbacks == Enum.sort([:id, :name | Agents.parts()])

    for agent <- Agents.all() do
      behaviours =
        agent.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

      assert Agent in behaviours, "#{inspect(agent)} doesn't say it is an agent"

      for part <- callbacks,
          do: assert(function_exported?(agent, part, 0), "#{agent.name()} has no #{part}")
    end
  end

  test "Claude Code, Codex and Antigravity, each with its own id, files and processes" do
    assert Enum.map(Agents.all(), & &1.id()) == ~w(claude codex antigravity)

    for field <- [
          & &1.id(),
          & &1.instructions(),
          &elem(&1.handoff(), 1),
          & &1.identity().thread
        ] do
      values = Enum.map(Agents.all(), field)
      assert values == Enum.uniq(values)
    end

    for agent <- Agents.all() do
      %{processes: processes} = agent.identity()
      assert processes != []
      # /proc keeps 15 characters of a name: a pattern must match those.
      for pattern <- processes,
          do: assert(String.length(String.trim_trailing(pattern, "*")) <= 15, pattern)
    end
  end

  test "every agent's firewall entries are entries of their lists, as the list writes them" do
    for agent <- Agents.all() do
      firewall = agent.firewall()

      assert Map.keys(firewall) -- Firewall.lists() == [],
             "#{agent.name()} names a list there isn't"

      # Every agent has a model's API somewhere, and a login it keeps.
      assert [_ | _] = Map.get(firewall, :trusted), "#{agent.name()} trusts no API"
      assert [_ | _] = Map.get(firewall, :protected), "#{agent.name()} protects no login"

      for {list, entries} <- firewall do
        assert {:ok, set} = Firewall.set_list(Firewall.new(), list, Enum.join(entries, "\n"))

        assert Map.fetch!(set, list) == entries,
               "#{agent.name()}'s #{list} isn't as the list writes it"
      end
    end
  end

  test "the manifest gives every agent each part, in its own lines" do
    groups =
      Agents.manifest()
      |> String.split("# ", trim: true)
      |> Map.new(fn group ->
        [name | lines] = String.split(group, "\n", trim: true)
        {name, Enum.map(lines, &String.split(&1, "\t"))}
      end)

    for agent <- Agents.all() do
      lines = Map.fetch!(groups, agent.name())
      assert ["block", agent.instructions()] in lines

      {form, path} = agent.handoff()
      source = if form == :command, do: "handoff-command.md", else: "handoff-skill.md"
      assert ["copy", source, path] in lines

      assert Enum.any?(lines, &match?(["mcp-" <> _ | _], &1)), "#{agent.name()} gets no MWT tools"

      for pattern <- agent.leaves(), do: assert(["ignore", pattern] in lines)

      for {retired, :command} <- agent.retired(),
          do: assert(["retire", retired, "handoff-command.md"] in lines)
    end
  end

  test "mwt carries the agents' own table, as they say it" do
    cli = File.read!(Path.join([:code.priv_dir(:mwt_client), "sandbox", "mwt-cli"]))
    [_, table] = Regex.run(~r/^agents_table='([^']*)'$/m, cli)
    assert table == Agents.identity_table()

    # And a function for each title it names.
    for agent <- Agents.all(),
        title = agent.identity().title,
        do: assert(cli =~ ~r/^#{title}_title\(\) \{$/m, "mwt has no #{title}_title")
  end
end
