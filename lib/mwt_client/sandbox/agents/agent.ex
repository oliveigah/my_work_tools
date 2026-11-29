defmodule MWTClient.Sandbox.Agents.Agent do
  @moduledoc """
  One agent MWT supports in the VM: how it gets each part of what every
  agent there gets (`MWTClient.Sandbox.Agents`). A module per agent
  implements every callback; none is optional, so an agent can't lack a
  part without saying how, in its own module.

  Paths are relative to the VM's Home. What a callback names is applied
  by the VM itself after every boot, from the steps
  `MWTClient.Sandbox.Agents.manifest/0` writes.
  """

  @typedoc "How `mwt mcp` is registered with the agent."
  @type tools ::
          {:toml, Path.t()}
          | {:json, Path.t()}
          | :claude_cli

  @typedoc """
  How `mwt` tells the agent asks: the names of its processes (shell
  patterns, as `/proc/PID/comm` has them: at most 15 characters), the
  variable that holds its thread's id in what it runs, how the thread's
  title is read, when the agent keeps one where `mwt` can read it
  (`priv/sandbox/mwt-cli` has a function `TITLE_title` for each), and the
  variable that holds its own pid, when it sets one.
  """
  @type identity :: %{
          processes: [String.t()],
          thread: String.t(),
          title: String.t() | nil,
          pid: String.t() | nil
        }

  @doc "Its id: what approvals and timelines call it, `mwt`'s agent."
  @callback id() :: String.t()

  @doc "Its name, for people."
  @callback name() :: String.t()

  @doc "The file it loads in every session, globally, which carries MWT's block."
  @callback instructions() :: Path.t()

  @doc """
  Where `/handoff` goes, and as what: a `:command`, MWT's command file as
  it is (`priv/sandbox/handoff-command.md`), or a `:skill`, the same steps
  as a skill (`MWTClient.Sandbox.Instructions.handoff_skill/0`), for an
  agent that offers commands only as skills.
  """
  @callback handoff() :: {:command | :skill, Path.t()}

  @doc "How MWT's own tools, `mwt mcp`, are registered with it."
  @callback tools() :: tools()

  @doc "How `mwt` tells it asks, and from which thread."
  @callback identity() :: identity()

  @doc """
  What an older MWT put in Home for this agent and no longer does: each
  is removed while it still holds what MWT wrote there, never once you
  changed it. `{path, :command}` names a file that held MWT's command.
  """
  @callback retired() :: [{Path.t(), :command}]
end
