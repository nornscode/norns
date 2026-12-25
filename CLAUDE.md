# Norns

## Project Overview

Open-source (MIT) durable agent runtime on BEAM. The orchestrator is a pure state machine — it dispatches tasks to workers and persists events, but never executes LLM calls or tools directly.

## Tech Stack

- **Language:** Elixir on BEAM/OTP
- **Web Framework:** Phoenix (REST + Channels + LiveView)
- **Database:** PostgreSQL via Ecto
- **Background Jobs:** Oban
- **Dev Environment:** Docker Compose (all mix commands run in containers)
- **License:** MIT

## Running Commands

```bash
docker compose run --rm -e POSTGRES_HOST=db app mix test
docker compose run --rm -e POSTGRES_HOST=db app mix ecto.migrate
docker compose run --rm -e MIX_ENV=test -e POSTGRES_HOST=db app mix test
```

## Project Structure

```
lib/norns/
  accounts/         — Account + ApiKey schemas; context (multi-tenancy, api/worker keys)
  agents/           — Agent schema; Agents context (isolation between account and subagents)
  subagents/        — Subagent, SubagentDef, Process (state machine), Replay (rebuild from the log), Messages, Registry, Recovery (resumes a run whose process died)
  conversations/    — Conversation schema + context (persistent chat history)
  runs/             — Run + RunEvent schemas, Runs context (event log)
  runtime/          — Event contracts, error taxonomy, retry policy
  gards/            — Gard + GardPort schemas; Gards context (worker affinity)
  hooks/            — Hook schema, Signature verification; Hooks context (webhook ingress)
  connections/      — Connection + Message schemas, Vault, Router (inbound), Outbound (replies), Gateways, Catalog
  credentials/      — Credential schema; Credentials context (secrets kept in core, stand-ins for tool tasks)
  oauth.ex, oauth/  — Personal sign-ins: OAuth apps, per-person grants keyed by the run's verified caller, sign-in links, refresh (docs/user-oauth.md)
  events.ex, events/ — The event bus: events log, deliveries that wait for a busy subscriber, the `publish` built-in (docs/events.md)
  triggers/         — Trigger schema + context (cron schedules in a time zone, one-time triggers, and event subscriptions, that start runs)
  schedules.ex      — Schedules a subagent makes for itself (the `schedule` built-ins), with per-Agent limits
  goals.ex, goals/  — Goals a subagent works toward over many runs: milestones, status note, metric, log (docs/goals.md)
  limits.ex         — Hooks a hosted operator plugs in: check before each LLM call, usage after it, Agent limit, retention days
  retention.ex      — Prunes finished runs past the account's retention period (hourly RetentionJob; off unless set)
  workers/          — WorkerRegistry, TaskQueue, ResumeSubagents, TriggerScheduler, ServerlessWorker(s) + Wake (wake-on-demand workers)
  tools/            — Tool struct (no handler), Builtins, Catalog, Idempotency

lib/norns_web/
  endpoint.ex       — Phoenix endpoint (REST + WebSocket + LiveView)
  router.ex         — API routes (authed + public hook ingest) + LiveView routes
  plugs/            — Auth (API bearer token), SessionAuth (browser cookies)
  cache_body_reader.ex — caches raw request body for hook signature verification
  controllers/      — Subagent, Run, Conversation, Trigger, Event, Hook, HookIngest, Gard, Tool, Worker, ServerlessWorker, Credential, Gateway (swaps stand-ins for secrets)
  channels/         — SubagentSocket/Channel (streaming), WorkerSocket/Channel (task dispatch)
  live/             — SubagentsLive, SubagentLive, RunLive, ToolsLive, GardsLive, AgentsLive, CostsLive
  components/       — Layouts (root + app)
  json.ex           — Serialization helpers
  mcp.ex, mcp/      — MCP server at /mcp: JSON-RPC over HTTP; each tool runs an /api/v2 controller action (docs/mcp.md)
```

## Debugging with nornsctl

`nornsctl` is a CLI tool for inspecting the runtime. Use it to check subagent state, inspect runs, and view event logs when debugging issues.

```bash
nornsctl subagents list                          # List all subagents
nornsctl subagents show <id>                     # Subagent details
nornsctl subagents status <id>                   # Live process state (idle, running, awaiting_llm, etc.)
nornsctl runs list [--subagent <id>] [--limit N] # List runs
nornsctl runs show <id>                       # Run details + failure inspector
nornsctl runs events <id> [--json]            # Full event log for a run
nornsctl runs retry <id>                      # Retry a failed run
nornsctl triggers list [--subagent <id>]         # List cron triggers
nornsctl triggers fire <id>                   # Fire a trigger now, outside its schedule
nornsctl workers list                         # Connected and asleep workers: capabilities, tools, gard, status
nornsctl gards list                           # List gards (worker execution contexts)
nornsctl gards create [--name N]              # Create a gard, prints its claim token once
nornsctl hooks list                           # List inbound webhooks
nornsctl hooks create --subagent <id> --name ... # Create a webhook, prints its delivery URL
nornsctl conversations list <subagent_id>        # List conversations
nornsctl conversations show <subagent_id> <key>  # Conversation details
```

Configuration is via environment (already set up in `.envrc`):
- `NORNS_URL` — API base URL
- `NORNS_API_KEY` — bearer token

When debugging a failing run, start with `nornsctl runs show <id>` to check the failure inspector, then `nornsctl runs events <id> --json` to see the full event log.

## Conventions

- The orchestrator NEVER executes anything — all work goes through connected workers
- Built-in tools (`wait`, `ask_human`, `launch_agent`, `list_agents`, `inspect_run`, the history tools `history_describe`, `history_search`, `history_query`, the self-scheduling tools `schedule`, `list_schedules`, `cancel_schedule`, the opt-in `ask_agent` for asking another Agent through a grant, the opt-in `publish` for the event bus, `find_tools` for a subagent whose tools load on demand, and the goal tools `goal_read`, `goal_update`, `milestone_complete`, offered while the subagent has an active goal, and `milestone_verdict` for a goal's checker) are intercepted by the orchestrator; all other tools are defined and registered by workers
- Code mode (`run_code`, `Norns.Tools.Code`) runs a model-written program on a code worker; every tool call the program makes is a normal core-dispatched call tagged `parent_tool_call_id`, and the program resumes by replay against that journal
- Follow standard Phoenix project conventions
- Keep contexts in `lib/norns/`, web layer in `lib/norns_web/`
- Create migrations with `mix ecto.gen.migration name`; never make up a version. Parallel branches that pick round numbers clash
- Every table has `account_id` — multi-tenancy enforced at the data model level
- Subagents and runs also have `agent_id`; controllers narrow every read and write to the key's agent scope (`NornsWeb.AgentScope`)
- Provider-neutral LLM format on the wire — workers translate to their LLM provider

## Architecture

- **Subagent process** is a pure state machine (GenServer): dispatches tasks, receives results, persists events
- **States:** `:idle`, `:awaiting_llm`, `:awaiting_tools`, `:waiting` (human input)
- **Workers** connect via `/worker` WebSocket, register capabilities `[:llm, :tools]`, receive task pushes
- **Conversations:** persistent chat history, keyed by external ID (auto-generated if not provided)
- **Events:** versioned (`schema_version: 1`), validated, provider-neutral format
- **Crash recovery:** replay from last checkpoint, re-dispatch pending tools; a pending `launch_agent` or `ask_agent` reattaches to its in-flight child run instead of relaunching. A process that dies while the node is up is resumed by `Subagents.Recovery`; a conversation has at most one active run (`docs/run-recovery.md`)
- **Idempotency:** deterministic keys for side-effecting tools; core issues and records them, the worker skips the repeat and reports `tool_duplicate`

## User docs

`site/` is the docs site (docs.nornscode.com, Astro Starlight). A change that users see updates it in the same PR:

- A new or changed `/api/v2` route goes in `openapi.yaml`. `test/norns_web/openapi_test.exs` fails without it. The API reference is built from that file; never edit the generated pages.
- A change in behavior goes in the guide that covers it, under `site/src/content/docs/`. Keep pages short: plain words, one point per sentence, a runnable example.
- After an SDK release, run `npm run sdks` in `site/` and commit `src/data/sdk-methods.json`.
- The quickstart's commands match the README's. `npm run check` compares them.

`cd site && npm ci && npm run dev` serves it; `npm run build` fails on a broken link.

## Design docs

`docs/` holds the plans and decisions. Start with `docs/roadmap.md` (sequencing) and `docs/decision-log.md` (what's built and why). `docs/plan-agent-builder.md` is the current product direction; `docs/gards.md` is the worker-affinity design; `docs/serverless-workers.md` is the wake-on-demand worker contract; `docs/connections.md` is shared messaging connections and the gateway protocol; `docs/history.md` is memory as search over the run log; `docs/mcp.md` is the MCP server; `docs/credentials.md` is credentials and the gateway; `docs/user-oauth.md` is personal sign-ins (each person's own OAuth tokens); `docs/plan-long-horizon.md` is the long-horizon agent roadmap and `docs/goals.md` its first phase; `docs/run-groups.md` is run groups; `docs/terminal-writes.md` is how a run ends and what a resumed call keeps. What belongs in core vs on top of it: `docs/decision-log.md` § What belongs in core.
