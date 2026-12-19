# Plan: Multi-node (high availability)

**Status:** Proposed (2026-10-16), revised 2026-12-19 against current code
**Goal:** the hosted instance runs on two or more machines, survives losing
any one of them (host reboot, deploy, crash) with runs resuming in under a
minute and workers reconnecting in seconds, and never runs one conversation
on two nodes at once.
**Relates to:** `decision-log.md` § "Open" > "Multi-node",
`lessons-absurd-production.md`, `nornscode/norns#17`
**Supersedes:** the libcluster + Horde note in `roadmap.md` and
`lib/norns/application.ex`

Norns runs as one node. Durability does not depend on that: a run is rebuilt
from its Postgres event log, so a restart loses nothing. What one node costs
is availability. On 2026-10-16 Fly rebooted hosts fleet-wide; the
`norns-runtime` machine was unreachable for eighteen minutes while Postgres
stayed up, every worker's WebSocket failed its handshake, and nothing could
dispatch until a redeploy placed a new machine. Every deploy is also a short
outage today. A second node on another host takes both.

HA has two halves: the app tier (this plan) and Postgres (section "Postgres"
below). Two app nodes on one database are still down when the database is.

---

## What is node-local today

Everything below lives in one BEAM. Two connected nodes run two independent
copies of each.

**Must be cluster-wide for correctness**

- **Subagent processes.** One per `{account_id, subagent_id,
  conversation_key}`, found through the local `Norns.SubagentRegistry` and
  started under the local `Norns.SubagentSupervisor`
  (`Norns.Subagents.Registry`, `Norns.Subagents.Process`). A message or a
  resume landing on node B starts a second process for a conversation node A
  already runs: two processes replaying one run means duplicate LLM calls and
  duplicate side effects. This is the dangerous case.
- **Orphan resume.** `Norns.Workers.ResumeSubagents.resume_orphans` runs at
  boot and resumes every `running` or `waiting` run with no process *on this
  node*. A second node would resume all of the first node's runs.
- **Generated conversation keys.** `Registry.send_message/4` names a new
  conversation `"run_#{System.unique_integer([:positive])}"`. That integer is
  unique per node only; two nodes can mint the same key. Must become a UUID.
- **Worker registry.** `Norns.Workers.WorkerRegistry` maps workers to channel
  pids, holds pending tasks (`task_id -> from_pid`), and pushes with `send/2`.
  The catalog (`Norns.Tools.Catalog`), `GET /api/v2/workers`, gards, the
  serverless wake and every subagent process read it. A worker connected to A
  is invisible to a run on B.
- **Connection ownership.** `Norns.Connections.Gateways` claims a connection
  with a unique key in the local `Norns.ConnectionOwners` registry and lists
  gateways from the local `Norns.ConnectorGateways`. Two gateway workers on
  two nodes would both hold the same Slack or Telegram connection, and
  `Outbound` would only find the one on its own node.
- **Hosted Slack (norns-cloud).** `NornsCloud.Hosted.Manager` starts one
  `Hosted.Slack` process per hosted connection at boot, on every node, and
  each claims the connection through `Gateways`. Same problem as above.

**Recoverable, but lost with the node today**

- **Task queue.** `Norns.Workers.TaskQueue` holds tool tasks that found no
  worker, in memory. A pending tool call is re-dispatched when its run
  resumes, so this is slow recovery, not loss.
- **Fire-and-forget tasks** under `Norns.TaskSupervisor`: run webhooks
  (`Norns.Runs.RunWebhooks`) and serverless wakes (`Norns.Workers.Wake`,
  which holds the request open up to an hour). A webhook in flight when the
  node dies is never sent.
- **In-process timers** in a subagent process (`wait`, `ask_agent` deadlines,
  task timeouts, steer debounce). Rebuilt from the event log on resume
  (`Replay` handles `waiting_for_timer`), so they move with the lease.

**Per-node caches, fine as they are**

`Norns.Credentials.GitHubApp` token cache (ETS), `NornsCloud.MCPAuth` JWKS
and `NornsCloud.PublicStats` (`persistent_term`). Each node fetches its own
copy. `NornsCloud.RateLimit` (ETS) counts per node, so the waitlist limit
becomes N per IP per hour on N nodes; acceptable, noted.

**Already safe:** run state, the event log and everything else in Postgres;
`Phoenix.PubSub` (cluster-wide once nodes connect, so `agent:<id>` topics,
LiveView updates and child-run completion for `launch_agent`/`ask_agent`
carry across); Oban cron (one leader through `Oban.Peers.Postgres`) and
`TriggerScheduler` (atomic `last_fired_at` claim); inbound connection
messages (unique `external_id`, so a Slack retry to the other node is
dropped); the MCP server (stateless per request).

---

## Approach: Postgres for truth, distribution for the fast path, no Horde

Horde's registry is a CRDT: during a partition both sides can hold a process
for the same key, and the duplicate is reconciled *after* it has made an LLM
call. That is the outcome this plan exists to prevent, so Horde is the wrong
primitive for exclusivity.

Mutual exclusion goes in Postgres, which every node already agrees on (the
Absurd / DBOS lesson). A node owns a thing by holding a lease row, renews it
on a timer, and stops the thing if it cannot. A partitioned node loses its
leases and fences itself; the survivor takes over. No consensus protocol, no
CRDT, and the same code runs on one node, where it also hardens resume
against a zombie process.

Erlang distribution (`dns_cluster` on Fly's private network) carries
cross-node sends, `:erpc` forwarding and PubSub. Nothing correctness-critical
depends on it: if distribution is down and Postgres is up, leases stay
correct and forwarding fails loudly.

One lease table serves every "exactly one owner" need, keyed by kind:

```
leases(kind, key, node, lease_until, inserted_at)   unique (kind, key)
  kind = "conversation"  key = "<account_id>:<subagent_id>:<conversation_key>"
  kind = "connection"    key = "<connection_id>"
```

---

## Phase 0: Cheap prerequisites (single node, no behaviour change)

- Conversation keys from `Ecto.UUID.generate/0` instead of
  `System.unique_integer/1`.
- Run webhooks and serverless wakes become Oban jobs instead of
  `Task.Supervisor` children, so a node dying mid-delivery retries elsewhere.
  The hour-long wake hold stays a job with a long timeout; if its node dies
  the worker sees the request drop and must keep running while its WebSocket
  is open (SDK contract note in `serverless-workers.md`).
- Confirm the production database's HA (see "Postgres").

## Phase 1: Conversation leases

The correctness primitive. Ships value on one node and unblocks the rest.

**Acquire.** `Registry.start_subagent/3` and `resume_subagent/4` first run:

```sql
INSERT INTO leases (kind, key, node, lease_until, inserted_at)
VALUES ('conversation', $key, $node, now() + $ttl, now())
ON CONFLICT (kind, key) DO UPDATE
  SET node = EXCLUDED.node, lease_until = EXCLUDED.lease_until
  WHERE leases.lease_until < now() OR leases.node = EXCLUDED.node
RETURNING node;
```

A row back: this node owns it, start the process. No row: another node holds
a live lease; return `{:error, {:owned_by, node}}` and the caller forwards.
The local registry still dedupes within a node.

**Renew.** The process renews every `ttl / 3` (ttl 30 s) with `UPDATE ... SET
lease_until = now() + $ttl WHERE kind = 'conversation' AND key = $key AND node
= $node RETURNING lease_until`, and tracks the monotonic time of its last
*confirmed* renewal. A renewal that errors or times out changes nothing and
is retried next tick: Postgres not answering says nothing about ownership,
and a 20-second database stall must not restart every subagent and redo its
in-flight LLM calls. Two things end the lease: the update returns no row
(another node won) or the local expiry passes with no confirmed renewal.
Either way the process logs it and exits `:lease_lost` without writing
another event. The new owner resumes from the log, the same path a crash
takes. Every event append also checks the lease (`WHERE EXISTS` on the lease
row with this node), so a process paused by a long GC or VM freeze past its
expiry cannot write after losing it.

**Release and hand-off.** Normal terminate deletes the row. On `SIGTERM`
(deploy, Fly host drain) the node releases all its leases and broadcasts
`{:leases_released, keys}`; the surviving node resumes those runs at once
instead of waiting out the ttl. That makes a rolling deploy a pause of a
second or two per run, not 30 seconds.

**Forwarding.** `send_message`, `reply_to_human`, `credential_connected`,
`cancel_run`, `stop_subagent`, `lookup` and `alive?` check the local registry
first, then the lease row, and `:erpc.call` the owning node. Callers in
`SubagentController`, `SessionController`, `SubagentLive` and the MCP tools
go through these functions already, so they need no change.

**Orphan resume** becomes "runs in `running` or `waiting` whose conversation
has no lease or an expired one", on a one-minute Oban cron on every node plus
on `:nodedown`. Each node races for the lease; one wins per conversation.

**Failover time.** Node crash: up to ttl (30 s) plus the next resume tick
(on `:nodedown`, usually immediate). Graceful shutdown: about a second.

**Tests.** Two processes race for one key and exactly one starts; a process
whose lease is stolen exits `:lease_lost` and appends nothing; renewals that
fail for less than the ttl keep it running; an append after expiry is
refused; resume picks up a run whose lease expired.

## Phase 2: Task queue to a table

`queued_tasks(id, account_id, tool_name, gard_id, payload, queued_at)`.
`enqueue` inserts; `flush` is `DELETE ... RETURNING *` over rows picked
`FOR UPDATE SKIP LOCKED`, so two nodes flushing the same tool split the rows.
The five-minute stale sweep becomes a `queued_at` cutoff on the phase 1 cron.
Fixes a real single-node gap too: queued tasks survive a restart.

## Phase 3: Worker connections table and cross-node dispatch

**Schema.** `worker_connections(account_id, worker_id, node, tools,
capabilities, gard_id, agent_scope, shared, draining, serverless,
connected_at, heartbeat_at)`, unique on `(account_id, worker_id)`. Tools as
the JSON the worker sent, so `available_tools/2` builds `%Tool{}` from it.

**Writes.** `WorkerChannel.join/3` upserts with this node's name after
`register_worker`; `terminate/2` deletes only if the stored node is this one
(a late terminate after a reconnect elsewhere must not evict the new row).
The heartbeat touches `heartbeat_at`; the cron deletes rows older than three
heartbeats, which covers a node that died without running `terminate`.

**Reads.** `available_tools`, `connected_workers`, `llm_available?`,
`conflicting_tools` and the gard and shared-worker variants become queries.
The catalog is read every LLM turn, so cache per node and invalidate on a
`workers:<account>` PubSub broadcast from join and terminate. A stale cache
only mis-advertises a tool for one turn; dispatch is the authority.

**Dispatch.** `dispatch_task` and `dispatch_llm_task` pick a worker from the
table. Local: push to the channel pid as today. Remote:
`:erpc.call(node, WorkerRegistry, :push_local, [...])`, which records the
pending task (`task_id -> from_pid`, a remote pid) on the owning node and
pushes. The result comes back through that node's channel and
`deliver_result` sends to the remote `from_pid` over distribution. If the
owning node is down the call fails fast and dispatch tries the next worker or
the queue. In-flight tasks on a dead node fail as "worker disconnected" when
the run resumes, the existing path; `@max_tool_attempts` counts on the run.

**Serverless wake** reads `worker_connections` and `queued_tasks`, so a worker
connected to A is not woken again from B. Two nodes both waking is harmless:
the wake handshake joins the incarnation already running.

**Gards.** `kick_gard_workers/2` and `drain_worker` broadcast on PubSub and
each node acts on its own sockets.

## Phase 4: Connection ownership

`Gateways.claim/2` takes a `connection` lease (same table, same renewal
rules, renewed by the claiming channel or `Hosted.Slack` process) and
registers locally. `owner/1` checks local first, then the lease's node, and
`Outbound` delivers `{:connection_deliver, payload}` over `:erpc` to the
owning node. `declared/1` and `serving/2` (Connections page) read the
`worker_connections` rows that carry connectors. When a holder goes away its
lease is deleted and `:connections_released` goes out over PubSub, so
gateways on every node reclaim.

**Hosted Slack (norns-cloud).** `Hosted.Manager` keeps running on every node
but starts a connection's process only where it wins the lease; the losers
retry on `:connections_released` and on a timer. Slack Events arrive at
whichever node Fly routes them to; `SlackEventsController` forwards the event
to the owning node (`:erpc`) and answers Slack within its 3-second window.

## Phase 5: Cluster, deploy, and prove it

- `{DNSCluster, query: System.get_env("DNS_CLUSTER_QUERY") || :ignore}` in
  the supervision tree (core and cloud). `rel/env.sh.eex` already exports
  `DNS_CLUSTER_QUERY`, a `RELEASE_NODE` from `FLY_PRIVATE_IP` and the IPv6
  distribution flags; missing are the dependency, the child, and
  `RELEASE_COOKIE` as a Fly secret.
- Replace `warn_if_unclustered_multi_node` with its opposite: warn when the
  lease table shows another node's live leases and `Node.list/0` is empty.
- A new `/health` endpoint (none exists today) reports node name, peers and
  lease count, wired to Fly http checks so a wedged machine leaves rotation.
- Two-node tests with OTP's `:peer`: run a subagent on A, kill A mid-step,
  assert B resumes within the lease window and the log holds exactly one
  `llm_request` per step; same for a worker on A serving a run on B, and a
  Slack connection held on A replying to a run on B.
- `fly scale count 2` for `norns-runtime`, both in `yyz` next to the
  database, on different hosts (Fly spreads machines in a region across
  hosts). Not a second region: every event-log write from a far node pays
  the round trip several times per step, and a region outage takes the
  database down too unless it is replicated across regions.
- Deploy strategy `rolling` with `max_unavailable = 1`, so one machine always
  serves. Workers' WebSockets reconnect to the other machine through Fly's
  proxy; the SDKs already reconnect with backoff.
- A failover drill before calling it done: `fly machine stop` one machine
  under load from the demo agents, and watch runs, workers and Slack move.
- Remove the single-node comments in `fly.example.toml`, `application.ex`,
  `roadmap.md` and `decision-log.md`.

---

## Postgres

The app tier cannot be more available than its database. Production uses
the `norns-db` instance in `yyz`. Before scaling the app:

- Confirm its plan has a hot standby with automatic failover (Fly Managed
  Postgres lists HA with automatic failover on its plans; check that ours
  is MPG and not a single-node legacy cluster). If it is not, migrating to
  an HA plan is step one of this whole plan and needs a short maintenance
  window with a fresh backup.
- Keep `Repo` pool, timeouts and reconnects tuned so a failover (typically
  tens of seconds) shows up as slow requests and retried renewals, not as
  crashed subagents. The lease rules in phase 1 already treat a database
  stall as "nothing changed".
- Point-in-time recovery and the backups already taken on Anson's Mac stay
  the disaster story; cross-region replicas are not in scope.

---

## Order and what each phase buys alone

| Phase | Buys on one node | Needed for two |
|---|---|---|
| 0 Prereqs | webhooks retry after a crash | yes |
| 1 Conversation leases | resume survives zombie processes; graceful hand-off | yes |
| 2 Queue table | queued tasks survive a restart | yes |
| 3 Worker connections | `GET /workers` from Postgres; catalog without a GenServer call | yes |
| 4 Connection ownership | nothing visible | yes |
| 5 Cluster + 2 machines | zero-downtime deploys, host failure survived | yes |

Phases 0 to 4 each merge and deploy with the machine count still at 1, via
the usual norns-cloud lock bump. Nothing here changes the worker protocol,
the SDKs or the REST API. Migrations go in core with fresh version numbers.

## Not in this plan

- **Horde / libcluster.** Replaced by leases plus `dns_cluster`.
- **Sticky routing** of workers to the node that owns their runs. Dispatch
  crosses nodes when it has to; the cost is one intra-cluster hop.
- **Netsplit between nodes with Postgres reachable from both.** Leases stay
  correct; forwarding fails until the split heals, and the phase 5 guard
  logs it. Rare on Fly's private network.
- **Cross-region active-active.** Needs a replicated database first.
