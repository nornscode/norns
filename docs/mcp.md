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
- Build and wire: `create_agent`, `update_agent`, `list_connectors`, `list_connections`, `get_connection`, `create_connection`, `update_connection`, `create_route`, `list_grants`, `create_grant`, `list_credentials`, `create_trigger`, `update_trigger`, `list_hooks`, `create_hook`, `list_workers`, `list_api_keys`, `create_api_key`
- Destructive (marked so clients confirm): `cancel_run`, `pause_agent`, `archive_subagent`, `push_agent_definition`, `delete_connection`, `delete_route`, `revoke_grant`, `delete_trigger`, `delete_hook`, `revoke_api_key`

`create_agent`, `update_agent`, `list_workers` and the key tools need a key over every Agent, as their REST routes do.

Secrets never pass through MCP. `create_connection` makes the connection without its tokens and returns `set_secrets_at`, the dashboard page where the person pastes them; credentials are added on `/credentials`. `create_api_key` is the exception, since its token is the result: it shows once, in the conversation.

An Agent made with `create_agent` is set to `workers: "shared"` unless the call says `"own"`, so the account's shared workers (a worker joined with `agents: "shared"`) serve its model calls and tool packs; `update_agent` switches it.

A typical build: `create_agent`, `push_agent_definition` (subagents with tools by name or pack from `list_tools`), `create_connection`, the person pastes secrets, `create_route`, then `send_message` or a real message to try it.

Runs started through `send_message` carry source `mcp`.

## OAuth

claude.ai connectors need OAuth. A host that issues its own tokens configures:

```elixir
config :norns, NornsWeb.MCP,
  authenticate: {MyApp.MCPAuth, :authenticate},
  resource_metadata_url: "https://example.com/.well-known/oauth-protected-resource"
```

`authenticate/1` gets the bearer token and returns `{:ok, %{account: account, agents: :all | [ids], key_name: name}}` or `:error`. The metadata URL goes in the 401's `WWW-Authenticate` header.
