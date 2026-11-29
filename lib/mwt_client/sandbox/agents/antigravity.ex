defmodule MWTClient.Sandbox.Agents.Antigravity do
  @moduledoc """
  Google Antigravity, as Zed runs it (its ACP server, `agy_acp_server`).

    * instructions: `~/.gemini/GEMINI.md`, which it loads as a global rule,
      and Gemini CLI as its global context;
    * handoff: a skill, `~/.gemini/config/skills/handoff/SKILL.md`. It
      lists to Zed only its built-in commands, so `/handoff` reaches it as
      text, and the skill says it is for that;
    * tools: `mcpServers.mwt` in `~/.gemini/config/mcp_config.json`, its
      global MCP servers;
    * identity: what it runs is under its harness (`localharness_external`,
      15 characters of it in `/proc`), under its ACP server;
      `ANTIGRAVITY_CONVERSATION_ID` names the conversation, which is Zed's
      thread. It keeps no title `mwt` can read;
    * firewall: Gemini Code Assist, where its model is with a Google
      login (`cloudcode-pa.googleapis.com`, and its daily channel), is
      trusted, only those names: the rest of googleapis.com is anyone's
      storage. Its login, in `~/.gemini/oauth_creds.json` and
      `~/.gemini/antigravity-acp/acp_token.json`, is protected. Google's
      token exchange is a credential endpoint already, for every grant;
    * leaves: `skills/system/run-workflow/`, which its ACP server puts at
      the top of the folder Zed opened it in.
  """
  @behaviour MWTClient.Sandbox.Agents.Agent

  @impl true
  def id, do: "antigravity"

  @impl true
  def name, do: "Google Antigravity"

  @impl true
  def instructions, do: ".gemini/GEMINI.md"

  @impl true
  def handoff, do: {:skill, ".gemini/config/skills/handoff/SKILL.md"}

  @impl true
  def tools, do: {:json, ".gemini/config/mcp_config.json"}

  @impl true
  def identity,
    do: %{
      processes: ["localharness*", "agy_acp_server*"],
      thread: "ANTIGRAVITY_CONVERSATION_ID",
      title: nil,
      pid: nil
    }

  @impl true
  def firewall,
    do: %{
      trusted: ~w(cloudcode-pa.googleapis.com daily-cloudcode-pa.googleapis.com),
      protected: [".gemini/oauth_creds.json", ".gemini/antigravity-acp/acp_token.json"]
    }

  @impl true
  def leaves, do: ["/skills/system/run-workflow/"]

  @impl true
  def retired, do: []
end
