# Agents and API keys

A **agent** is an isolation level between an account and its subagents (the Nine
Agents: one world tree, separate worlds). Use one per product or subagent
family, e.g. `default` for Fulla and `goodhype` for GoodHype.

## What an agent isolates

- **Subagents and runs.** Every subagent belongs to one agent; its runs carry the
  same `agent_id`.
- **Sub-subagents.** `list_agents`, `launch_agent`, `inspect_run` and
  the history tools only see the calling subagent's agent. A name in another agent
  reads as not found. `SubagentPolicy` still applies on top.
- **Run webhooks.** A webhook with a `agent_id` hears only that agent. One
  with no agent hears every agent, and only an all-agent key can see it.
- **Conversations, triggers, hooks, events.** Scoped through their subagent.
  `POST /events` fires only the triggers of subagents in the key's agents.
- **Workers and gards.** A worker connection, a gard and a serverless
  worker each serve an agent scope: `"all"` or a list of agents. A worker is
  offered to, and takes tool and LLM tasks from, only runs of the agents it
  serves, so a tool name served in one agent never reaches another agent's
  run. See *Workers* below.

## Asking another Agent

Agents don't see each other, with one exception: an Agent may ask another
at a **door**, if the other Agent granted it.

- **Doors** are declared in the definition: `"doors": [{"name": "family",
  "subagent": "sam-family"}]`. The subagent answers asks at that door.
- **Grants** are made by the Agent being asked: `POST
  /api/v2/agents/:agent/grants {"from": "family", "door": "family",
  "expires_at": ...}`, listed with `GET .../grants` (incoming, outgoing,
  doors) and revoked with `DELETE .../grants/:id`; or on the Agent's page.
- **`ask_agent`** (`agent`, `door`, `message`, `deadline_minutes`) is a
  built-in a subagent gets only by naming it in `builtins`. The asking run
  parks until the door's run ends. Results: `ask_answered`, `ask_declined`
  (the door's run was cancelled), `ask_no_grant`, `ask_door_required`
  (several doors granted, none named), `ask_timed_out` (default 4 hours, max
  7 days; the door's run is cancelled) and `ask_failed`.
- The door's run carries caller kind `agent`, via `ask`, with the asking
  Agent's slug, acting for whoever the asking run acted for. Its own tool
  list and `caller_rules` decide what it may answer.

Same account only, for now.

## What it does not isolate

The tool catalog page shows every agent's workers. Subagent names stay unique
per account. Agents say *who sees what*; gards say *where tools run*.

## Workers

Which agents a worker connection serves is settled when it joins
`worker:lobby`:

| worker | serves |
|---|---|
| in a gard (`gard` + `claim_token`) | the gard's agents; the key must cover all of them |
| joins with `agents: "all"` or `agents: [id or slug, ...]` | those, if its key covers them |
| joins with `agents: "shared"` | the Agents set to `workers: "shared"` that its key covers, kept current as they change |
| names no agents, has a serverless declaration | the declaration's agents |
| names no agents, key over some agents | the key's agents |
| names no agents, key over all agents (or an account key) | the default agent |

So a worker that predates agents keeps serving the default agent, where
every subagent that predates agents lives, and serving every agent is opt-in:
shared infrastructure such as a sandbox provisioner (Bubbo) or a host-tools
worker (fulla-host) joins with `agents: "all"`. A key over some agents can
now open the worker socket, so a product's own worker can run on that
product's key and never be offered elsewhere.

Gards take `agents` on create (`"all"` or ids/slugs; default: the default
agent), fixed after. A run may be bound only to a gard serving its agent;
another agent's gard reads as not found. Serverless workers take `agents`
on create and update, same default. `GET /workers`, `/gards` and
`/serverless_workers` report `agents`.

A task with no agent (a caller outside a subagent run) matches any worker
except a shared one.

### Own and shared workers

Each Agent says who may serve its runs, in `workers`:

- `"own"` (the default): workers that name it, through their key, a gard
  or `agents: [...]`, and workers that serve every Agent by choice
  (`agents: "all"`). An app with its own worker (pls, GoodHype, Mimir)
  stays here, and a shared worker never sees its runs, even while its own
  worker is down.
- `"shared"`: also the account's shared workers. An Agent built in the
  platform (over MCP, or a definition push with no app behind it) has no
  worker of its own; a shared worker with `llm` serves its model calls and
  the packs it lists.

Set it on `POST /api/v2/agents` or `PATCH /api/v2/agents/:agent`
(`{"workers": "shared"}`), with MCP `create_agent` (default `"shared"`)
or `update_agent`, or on the Agent page. A worker joins as shared with
`agents: "shared"`; the registry re-reads the shared Agents when one is
created, switched, archived or restored, and hands the shared workers any
work already queued for them. A shared worker may not also be a gateway
(`connectors`). `GET /workers` shows `shared: true` and the Agents it
serves now.

## Keys

All keys live in `api_keys`, listed and revoked by name:

| kind | scope | can do |
|---|---|---|
| `api` | `{"agents": "all"}` | everything (the account's full power, dashboard included) |
| `api` | `{"agents": [id or slug, ...]}` | REST + subagent socket, only for those agents' subagents, runs, conversations, triggers, hooks, run webhooks; `GET /agents` lists only those. The worker socket, serving only those agents. 403 on keys, agents, gards, workers, serverless workers. No dashboard. |
| `worker` | `{"gard_id", "capabilities"}` | the worker socket for one gard, serving the gard's agents; 403 on all REST |

Tokens: `nrn_…` api, `nrnw_…` worker. Shown once, on create.

The old `accounts.api_keys` map still authenticates as full power (tests and
legacy setups), but the agents migration moves every value into the table
as an all-agent `api` key named after its map key, so production keys are
now revocable.

## Creating things

- Dashboard: **agents & keys** (`/agents`): create an agent, mint a key over
  all agents or chosen ones (token shown once), revoke any key.
- API (all-agent key): `POST /api/v2/subagents {"name": "GoodHype"}`, then
  `POST /api/v2/keys {"name": "goodhype", "scope": {"kind": "api", "agents": ["goodhype"]}}`.
- `POST /api/v2/subagents` takes `agent` (id or slug). Left out: the default
  agent on an all-agent key, the key's agent on a one-agent key; a key over
  several agents must name one. Subagents do not move between agents.

## Known gaps

- Revoking a key does not end a dashboard session already signed in with
  it (the session stores the account, not the key) or an open subagent socket.
- Tokens are stored in plaintext, as before.
- No per-agent quotas or billing.
