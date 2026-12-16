# MCP server

Norns serves MCP at `/mcp`, so Claude (Claude Code, Claude Desktop, claude.ai) can work an account: look at Agents, subagents and runs, send messages, answer waiting runs, record outcomes, pause, cancel and archive.

## Connect

Claude Code, with an api key:

```bash
claude mcp add --transport http norns https://<your-norns>/mcp \
  --header "Authorization: Bearer $NORNS_API_KEY"
```

Any client that speaks Streamable HTTP and can send a bearer header works the same way. A key over some Agents sees only those Agents; a worker key is refused.

## Tools

Each tool is an `/api/v2` action, run with the caller's scope (`NornsWeb.MCP.Tools`).

- Read: `list_agents`, `get_agent`, `get_agent_definition`, `get_agent_spend`, `list_subagents`, `get_subagent`, `get_subagent_status`, `list_conversations`, `get_conversation`, `list_runs`, `get_run`, `get_run_summary`, `get_run_events` (paged), `list_run_outcomes`, `list_triggers`, `list_tools`, `get_tool_health`
- Write: `send_message`, `reply_to_run`, `record_outcome`, `retry_run`, `fork_run`, `fire_trigger`, `resume_agent`, `restore_subagent`
- Destructive (marked so clients confirm): `cancel_run`, `pause_agent`, `archive_subagent`, `push_agent_definition`

Runs started through `send_message` carry source `mcp`.

## OAuth

claude.ai connectors need OAuth. A host that issues its own tokens configures:

```elixir
config :norns, NornsWeb.MCP,
  authenticate: {MyApp.MCPAuth, :authenticate},
  resource_metadata_url: "https://example.com/.well-known/oauth-protected-resource"
```

`authenticate/1` gets the bearer token and returns `{:ok, %{account: account, agents: :all | [ids], key_name: name}}` or `:error`. The metadata URL goes in the 401's `WWW-Authenticate` header.
