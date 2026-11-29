defmodule MWTClient.Sandbox.Agents.Codex do
  @moduledoc """
  Codex, as Zed runs it (`codex-acp`) and in a terminal.

    * instructions: `~/.codex/AGENTS.md`, its global file;
    * handoff: a skill, `~/.codex/skills/handoff/SKILL.md`. Zed lists
      Codex's skills, as `$handoff`, and its built-in commands, and
      nothing else: a custom prompt (`~/.codex/prompts`), where an older
      MWT put `/handoff`, never shows there, so that one goes;
    * tools: `[mcp_servers.mwt]` in `~/.codex/config.toml`;
    * identity: its process is `codex`, `CODEX_THREAD_ID` names the
      thread, and its state database holds the thread's title.
  """
  @behaviour MWTClient.Sandbox.Agents.Agent

  @impl true
  def id, do: "codex"

  @impl true
  def name, do: "Codex"

  @impl true
  def instructions, do: ".codex/AGENTS.md"

  @impl true
  def handoff, do: {:skill, ".codex/skills/handoff/SKILL.md"}

  @impl true
  def tools, do: {:toml, ".codex/config.toml"}

  @impl true
  def identity,
    do: %{processes: ["codex*"], thread: "CODEX_THREAD_ID", title: "codex", pid: nil}

  @impl true
  def retired, do: [{".codex/prompts/handoff.md", :command}]
end
