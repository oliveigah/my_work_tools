defmodule MWTClient.Sandbox.Agents do
  @moduledoc """
  The agents MWT supports in the VM, and what every one of them gets: the
  same parts for each, each made the way that agent takes it, in a module
  of its own that implements `MWTClient.Sandbox.Agents.Agent`: Claude Code
  (`Agents.Claude`), Codex (`Agents.Codex`) and Google Antigravity
  (`Agents.Antigravity`). None is MWT's first: each part is said for each.

  What every agent gets (`parts/0`):

    * `:instructions` - MWT's standing text, as a block in the file it
      loads globally in every session (`MWTClient.Sandbox.Instructions`),
      and with it all that text asks of an agent: slots and handoffs,
      grants, and, while OptMem is on, its memory (`~/.optmem/memo wake`
      before anything else);
    * `:handoff` - `/handoff`, typed in its thread in Zed, which hands its
      work off: as a command where Zed lists the agent's commands, as a
      skill where it lists only skills;
    * `:tools` - MWT's own tools, `mwt mcp`, as the MCP server `mwt`;
    * `:identity` - how `mwt` tells an ask comes from it, and from which
      thread, for approvals and timelines;
    * `:firewall` - what it adds to the firewall's lists: its model's API,
      trusted; its login's files, protected; where that login mints a new
      credential (`firewall/1`, which `MWTClient.Sandbox.Firewall` reads);
    * `:leaves` - what it leaves in the folders it works in, which git in
      the VM ignores, so a slot it worked in stays clean;
    * `:retired` - what an older MWT put there for it, and no longer does.

  What the VM gives every program, any agent's alike, isn't a part: the
  `mwt` command and its guides, MWT's CA, the `BROWSER` hook
  (`MWTClient.Sandbox.Browser`) and the memo tool.

  The VM applies the parts itself, after every boot (`priv/sandbox/mwt-boot`),
  from the steps `manifest/0` writes to `/mnt/mwt/agents.manifest`: the
  script knows how to do each kind of step, and nothing of any agent.
  `mwt` tells agents apart with `identity_table/0`, which
  `priv/sandbox/mwt-cli` carries as it is, since the command runs before
  any inbox does, in tests too: a test holds the two equal.
  """

  alias MWTClient.Sandbox.Agents.{Antigravity, Claude, Codex}

  @agents [Claude, Codex, Antigravity]
  @parts [:instructions, :handoff, :tools, :identity, :firewall, :leaves, :retired]

  @doc "The agents MWT supports, each a module of `MWTClient.Sandbox.Agents.Agent`."
  @spec all() :: [module()]
  def all, do: @agents

  @doc "What every agent gets, each part a callback of `MWTClient.Sandbox.Agents.Agent`."
  @spec parts() :: [atom()]
  def parts, do: @parts

  @doc """
  What every agent adds to the firewall's list `list`, in the order of
  `all/0`, each entry once.

      iex> "*.anthropic.com" in MWTClient.Sandbox.Agents.firewall(:trusted)
      true
  """
  @spec firewall(:trusted | :blocked | :protected | :mints) :: [String.t()]
  def firewall(list) do
    @agents
    |> Enum.flat_map(&Map.get(&1.firewall(), list, []))
    |> Enum.uniq()
  end

  @doc "The agents' names, for people, as a sentence says them: `A, B and C`."
  @spec names() :: String.t()
  def names do
    {last, others} = @agents |> Enum.map(& &1.name()) |> List.pop_at(-1)
    if others == [], do: last, else: Enum.join(others, ", ") <> " and " <> last
  end

  @doc "The files in Home that carry MWT's block, one per agent."
  @spec instruction_files() :: [Path.t()]
  def instruction_files, do: Enum.map(@agents, & &1.instructions())

  @doc """
  The steps the VM takes after every boot to give each agent its parts, a
  line each, tab-separated, paths relative to Home, files named from
  `/mnt/mwt`:

    * `block FILE` - MWT's block (`agents-block.md`) at the top of FILE;
    * `copy SOURCE FILE` - SOURCE, put back as MWT has it;
    * `retire FILE SOURCE` - FILE removed while it holds SOURCE;
    * `mcp-toml FILE`, `mcp-json FILE`, `mcp-claude` - `mwt mcp` as the
      server `mwt`, in a TOML or JSON file, or through Claude Code's command;
    * `ignore PATTERN` - PATTERN in git's excludes file, in a block of
      every agent's, put back whole.

      iex> MWTClient.Sandbox.Agents.manifest() =~ "block\\t.codex/AGENTS.md\\n"
      true
  """
  @spec manifest() :: String.t()
  def manifest do
    Enum.map_join(@agents, "", fn agent ->
      lines =
        [
          ["# " <> agent.name()],
          ["block", agent.instructions()],
          handoff_step(agent.handoff()),
          tools_step(agent.tools())
        ] ++
          Enum.map(agent.leaves(), &["ignore", &1]) ++
          Enum.map(agent.retired(), &retired_step/1)

      Enum.map_join(lines, "", &(Enum.join(&1, "\t") <> "\n"))
    end)
  end

  defp handoff_step({:command, path}), do: ["copy", "handoff-command.md", path]
  defp handoff_step({:skill, path}), do: ["copy", "handoff-skill.md", path]

  defp tools_step({:toml, path}), do: ["mcp-toml", path]
  defp tools_step({:json, path}), do: ["mcp-json", path]
  defp tools_step(:claude_cli), do: ["mcp-claude"]

  defp retired_step({path, :command}), do: ["retire", path, "handoff-command.md"]

  @doc """
  How `mwt` tells each agent asks: a line each,
  `ID|PROCESSES|THREAD|TITLE|PID`, its processes as shell patterns apart
  by spaces, the variable that names its thread, the function that reads
  the thread's title, and the variable that holds its own pid, the last
  two empty when it has none.

      iex> MWTClient.Sandbox.Agents.identity_table() |> String.split("\\n") |> hd()
      "claude|claude*|CLAUDE_CODE_SESSION_ID|claude|CLAUDE_PID"
  """
  @spec identity_table() :: String.t()
  def identity_table do
    Enum.map_join(@agents, "\n", fn agent ->
      %{processes: processes, thread: thread, title: title, pid: pid} = agent.identity()
      Enum.join([agent.id(), Enum.join(processes, " "), thread, title || "", pid || ""], "|")
    end)
  end

  @doc """
  The variables an agent's commands carry about it: its thread's, and its
  own pid's. A test that runs `mwt` clears them all, whichever agent runs
  the suite.
  """
  @spec variables() :: [String.t()]
  def variables do
    Enum.flat_map(@agents, fn agent ->
      %{thread: thread, pid: pid} = agent.identity()
      Enum.reject([thread, pid], &is_nil/1)
    end)
  end
end
