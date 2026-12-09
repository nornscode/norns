# Realms and API keys

A **realm** is an isolation level between a tenant and its agents (the Nine
Realms: one world tree, separate worlds). Use one per product or agent
family, e.g. `default` for Fulla and `goodhype` for GoodHype.

## What a realm isolates

- **Agents and runs.** Every agent belongs to one realm; its runs carry the
  same `realm_id`.
- **Sub-agents.** `list_agents`, `launch_agent`, `list_runs` and
  `inspect_run` only see the calling agent's realm. A name in another realm
  reads as not found. `SubagentPolicy` still applies on top.
- **Run webhooks.** A webhook with a `realm_id` hears only that realm. One
  with no realm hears every realm, and only an all-realm key can see it.
- **Conversations, triggers, hooks, events.** Scoped through their agent.
  `POST /events` fires only the triggers of agents in the key's realms.
- **Workers and gards.** A worker connection, a gard and a serverless
  worker each serve a realm scope: `"all"` or a list of realms. A worker is
  offered to, and takes tool and LLM tasks from, only runs of the realms it
  serves, so a tool name served in one realm never reaches another realm's
  run. See *Workers* below.

## What it does not isolate

The tool catalog page shows every realm's workers. Agent names stay unique
per tenant. Realms say *who sees what*; gards say *where tools run*.

## Workers

Which realms a worker connection serves is settled when it joins
`worker:lobby`:

| worker | serves |
|---|---|
| in a gard (`gard` + `claim_token`) | the gard's realms; the key must cover all of them |
| joins with `realms: "all"` or `realms: [id or slug, ...]` | those, if its key covers them |
| names no realms, has a serverless declaration | the declaration's realms |
| names no realms, key over some realms | the key's realms |
| names no realms, key over all realms (or a tenant key) | the default realm |

So a worker that predates realms keeps serving the default realm, where
every agent that predates realms lives, and serving every realm is opt-in:
shared infrastructure such as a sandbox provisioner (Bubbo) or a host-tools
worker (fulla-host) joins with `realms: "all"`. A key over some realms can
now open the worker socket, so a product's own worker can run on that
product's key and never be offered elsewhere.

Gards take `realms` on create (`"all"` or ids/slugs; default: the default
realm), fixed after. A run may be bound only to a gard serving its realm;
another realm's gard reads as not found. Serverless workers take `realms`
on create and update, same default. `GET /workers`, `/gards` and
`/serverless_workers` report `realms`.

A task with no realm (a caller outside an agent run) matches any worker.

## Keys

All keys live in `api_keys`, listed and revoked by name:

| kind | scope | can do |
|---|---|---|
| `api` | `{"realms": "all"}` | everything (the tenant's full power, dashboard included) |
| `api` | `{"realms": [id or slug, ...]}` | REST + agent socket, only for those realms' agents, runs, conversations, triggers, hooks, run webhooks; `GET /realms` lists only those. The worker socket, serving only those realms. 403 on keys, realms, gards, workers, serverless workers. No dashboard. |
| `worker` | `{"gard_id", "capabilities"}` | the worker socket for one gard, serving the gard's realms; 403 on all REST |

Tokens: `nrn_…` api, `nrnw_…` worker. Shown once, on create.

The old `tenants.api_keys` map still authenticates as full power (tests and
legacy setups), but the realms migration moves every value into the table
as an all-realm `api` key named after its map key, so production keys are
now revocable.

## Creating things

- Dashboard: **realms & keys** (`/realms`): create a realm, mint a key over
  all realms or chosen ones (token shown once), revoke any key.
- API (all-realm key): `POST /api/v1/realms {"name": "GoodHype"}`, then
  `POST /api/v1/api_keys {"name": "goodhype", "scope": {"kind": "api", "realms": ["goodhype"]}}`.
- `POST /api/v1/agents` takes `realm` (id or slug). Left out: the default
  realm on an all-realm key, the key's realm on a one-realm key; a key over
  several realms must name one. Agents do not move between realms.

## Known gaps

- Revoking a key does not end a dashboard session already signed in with
  it (the session stores the tenant, not the key) or an open agent socket.
- Tokens are stored in plaintext, as before.
- No per-realm quotas or billing.
