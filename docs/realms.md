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

## What it does not isolate

Workers, gards, serverless workers and the tool catalog are tenant-wide.
Realms say *who sees what*; gards say *where tools run*. An agent in any
realm can dispatch into any gard. Agent names stay unique per tenant.

## Keys

All keys live in `api_keys`, listed and revoked by name:

| kind | scope | can do |
|---|---|---|
| `api` | `{"realms": "all"}` | everything (the tenant's full power, dashboard included) |
| `api` | `{"realms": [id or slug, ...]}` | REST + agent socket, only for those realms' agents, runs, conversations, triggers, hooks, run webhooks; `GET /realms` lists only those. 403 on keys, realms, gards, workers, serverless workers. No dashboard, no worker socket. |
| `worker` | `{"gard_id", "capabilities"}` | the worker socket for one gard; 403 on all REST |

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
