defmodule MWTClient.Sandbox.Agents.Claude do
  @moduledoc """
  Claude Code, as Zed runs it (`claude-agent-acp`) and in a terminal.

    * instructions: `~/.claude/CLAUDE.md`, its user memory;
    * handoff: a command, `~/.claude/commands/handoff.md`, which Zed lists
      as `/handoff`;
    * tools: `claude mcp add-json --scope user`, Claude Code's own command,
      since `~/.claude.json` is its state, rewritten while it runs;
    * identity: its process is `claude`, `CLAUDE_CODE_SESSION_ID` names the
      session, the session's file holds its title, and `CLAUDE_PID` is
      Claude Code's own pid;
    * firewall: its API and its login's sites (Anthropic's, claude.ai,
      claude.com) are trusted; its login, `~/.claude/.credentials.json`
      (and an API key in `~/.claude.json`), is protected; and where it
      refreshes that login and makes an API key from it are credential
      endpoints.
  """
  @behaviour MWTClient.Sandbox.Agents.Agent

  @impl true
  def id, do: "claude"

  @impl true
  def name, do: "Claude Code"

  @impl true
  def instructions, do: ".claude/CLAUDE.md"

  @impl true
  def handoff, do: {:command, ".claude/commands/handoff.md"}

  @impl true
  def tools, do: :claude_cli

  @impl true
  def identity,
    do: %{
      processes: ["claude*"],
      thread: "CLAUDE_CODE_SESSION_ID",
      title: "claude",
      pid: "CLAUDE_PID"
    }

  @impl true
  def firewall,
    do: %{
      trusted: ~w(*.anthropic.com *.claude.ai *.claude.com),
      protected: [".claude/.credentials.json", ".claude.json"],
      mints: ~w(
        platform.claude.com/v1/oauth/token
        api.anthropic.com/api/oauth/claude_cli/create_api_key
      )
    }

  @impl true
  def leaves, do: []

  @impl true
  def retired, do: []
end
