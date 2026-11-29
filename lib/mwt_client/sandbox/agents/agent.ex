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
  What the agent adds to the firewall's lists (`MWTClient.Sandbox.Firewall`),
  by list, as an entry of that list is written: where its model's API is,
  on `:trusted`; the files that hold its login, on `:protected`; where that
  login is exchanged for a new credential, on `:mints`. A list it adds
  nothing to is left out.
  """
  @type firewall :: %{
          optional(:trusted | :blocked | :protected | :mints) => [String.t()]
        }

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
  What it adds to the firewall's lists: they come with MWT's own in a new
  firewall, and the protected paths and credential endpoints reach a saved
  one too (`MWTClient.Sandbox.Firewall.upgrade/1`).
  """
  @callback firewall() :: firewall()

  @doc """
  What it leaves in the folders it works in, which git in the VM ignores
  in every repository, as git's excludes file writes a pattern (a leading
  `/` for a folder's top): a slot it leaves one in stays clean.
  """
  @callback leaves() :: [String.t()]

  @doc """
  What an older MWT put in Home for this agent and no longer does: each
  is removed while it still holds what MWT wrote there, never once you
  changed it. `{path, :command}` names a file that held MWT's command.
  """
  @callback retired() :: [{Path.t(), :command}]
end
