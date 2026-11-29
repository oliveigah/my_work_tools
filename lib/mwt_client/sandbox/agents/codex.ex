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
      thread, and its state database holds the thread's title;
    * firewall: OpenAI's and ChatGPT's sites, where its model is, are
      trusted; its login, `~/.codex/auth.json`, is protected; and where it
      refreshes that login, and where an OpenAI key makes another, are
      credential endpoints.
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
  def firewall,
    do: %{
      trusted: ~w(*.openai.com *.chatgpt.com),
      protected: [".codex/auth.json"],
      mints: ~w(
        auth.openai.com/oauth/token
        api.openai.com/v1/realtime/client_secrets
        api.openai.com/v1/organization/admin_api_keys
      )
    }

  @impl true
  def leaves, do: []

  @impl true
  def retired, do: [{".codex/prompts/handoff.md", :command}]
end
