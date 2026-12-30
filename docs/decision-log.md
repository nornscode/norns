# Decision Log

Last updated: 2026-12-30

## Product Decisions

### What belongs in core: lifecycle, not choreography (2026-12-20)

Core is the runtime. It owns what has to hold however the agents reason:
the lifecycle of runs (the event log, crash recovery, waking on triggers,
schedules and front doors), identity and policy (Agents, verified callers,
grants, pause, spend caps), and the primitives agents coordinate through
(`launch_agent`, `ask_agent`, `ask_human`, goals as data, outcomes,
history). How agents work together (roles, planners and executors, debate,
how a goal is split into tasks, swarm boards) lives above core: in SDK
libraries, in tool packs and their workers, or in agents running on Norns.

The test for a new core feature: does it have to hold when nobody is
watching and no worker is up (a cap, a cancel, a durable wait), and would
more than one coordination style use it? If yes, core. If it is one way of
coordinating, it is built on Norns, not in it.

Swarms were the first case. The proposed swarm board (items, leases, joins,
checker) moved out of core into a separate service. Core gained only run
groups with a spend cap (below), which any batch, import or swarm needs.

### An app works on a user's Agents through the key it made (built 2026-12-30)

An app that gives each user a creator key hands the token over and keeps no
copy, so it could make Agents for its users but not show them. It now sends
its own key with `norns-creator-key: <name>`, and the request reaches only
that key's Agents. This gives the app nothing new: it could already replace
the key and use the token. The app stays the caller, so runs it starts this
way still act for the user it names. The response repeats the header: a
server from before it ignores the header and answers for the app's own
Agents, so a client must check.

### One active run per conversation, recovered while the node is up (built 2026-12-24)

A subagent process that died while the node stayed up stayed dead until the
next boot. Its run stayed active with no process. The next message opened a
second run beside it, and a reply could reach the wrong one.

Now `Norns.Subagents.Recovery` monitors every process the registry starts.
After an abnormal exit it resumes the conversation's active run, with
backoff. A conversation that dies too often within the window has its run
failed with `recovery_exhausted`. A process that starts on a conversation
takes up the run already active there, so a send and a resume can race
without harm. Boot recovery and its periodic sweep work run by run and
include `pending`. Steer ends the old run before it inserts the successor,
in one transaction. Nothing chooses between two active runs in one
conversation: recovery logs them and refuses, a send is `busy`, and
`Norns.Runs.ActiveRuns` reconciles only plans an operator reviewed. The
partial unique index that enforces the rule is staged in
`priv/repo/staged_migrations/` until existing duplicates are reconciled
(`docs/run-recovery.md`).

A process owns a run by claiming its ID in the registry. An end for a run
with no process checks that claim under the run's lock, so an orphan cancel
and a resume cannot both win. Every resume by ID passes one gate for
pause, archive and duplicates, including a parent bringing back its child.
A steer's whole handover, every message included, commits together, and its
side effects wait for the commit. A send whose process dies mid-call is
`indeterminate`, not `busy`. Fresh conversation keys are UUIDs, never a
counter that restarts with the VM. The audit and reconcile run only on the
live node: `bin/norns eval` would boot a second runtime.

### A run's end is one write, and the log's end wins (built 2026-12-22)

A run's end used to be two writes: the terminal event, then the row. A
crash between them left an ended log under an active row, which boot
recovery resumed and ran again: another model call, another end. Now
`Runs.end_run/4` writes the event, the row and the saved conversation in
one transaction, and refuses a second end when the log already has one. A
run resumed onto an ended log (rows left by the old code, or an orphan
cancel that lost the race) is settled from the log: row and conversation
are written to match the end, the end is announced once, and nothing is
dispatched. The child notice and broadcasts still follow the commit, so a
crash right after it can lose them (`docs/terminal-writes.md`).

A resumed tool call now carries the idempotency key and the gard its
`tool_call` event recorded, instead of working them out again from the
catalog. Core restarting before its workers left the catalog empty, so
the call went out with no key, or queued for the run's gard when it had
gone to an account-wide worker. Both cases led to the effect running twice.
`tool_call` events record `gard` and `pack` for this, and a call whose
worker is not back is judged by its recorded pack. Only core's own events
supply these fields; a model's call has them stripped. Older events
without them fall back to the old routing.

### Run groups (built 2026-12-21)

A run group is a set of runs in one Agent that can be listed, capped and
cancelled together (`Norns.Runs.Groups`, `docs/run-groups.md`). A run joins
one when its message names `group_id`, and its children join with it. The
group's `budget_usd` is checked before every LLM call of every run in it,
from the same usage and prices as the Agent caps; at or over it the run
fails `budget_exceeded` and the group stops taking runs, without pausing the
Agent. Cancelling a group cancels its runs under way. The cap is in core
because a service outside it can only react after the money is spent.

### Code mode: programs call tools through core (built 2026-12-18)

A model that chains tools ("search, then read what matched") spends a full
turn, and a full context resend, on each call. With `"load": "code"` or
`"code": true` in a subagent's tool policy, the model gets `run_code`: it
writes a short Python program that calls its tools as functions, and the
program's return value is one tool result. Core writes `run_code`'s
description from the catalog, one typed stub per allowed tool.

The program runs on a worker that serves `run_code`, in Monty (Pydantic's
sandboxed Python subset), never in core. Each call the program makes pauses
it; core runs that call like a call from the model (policy, caller rules,
idempotency key, credentials, dispatch to whoever serves the tool) and logs
it with `parent_tool_call_id`. Then core sends the program back with the
journal of calls so far, and the worker replays it to the next call. The
journal is read from the log, so a crashed run resumes a program the same
way. We chose replay over storing interpreter snapshots: nothing opaque in
the log, no snapshot trust or format problem, and a resumed program needs
no worker that remembers it. Built-ins are not callable from a program yet.
Plan: `plan-code-mode.md`.

### Shared workers serve only Agents that opt in (2026-12-16)

An Agent built over MCP or in the dashboard has no worker of its own, so
its runs stalled at the first model call. A worker that serves every
Agent would fix that, but it would also take pls's, GoodHype's and
Mimir's calls, and a "fallback when nobody else is connected" rule would
hand pls's runs to it whenever pls's worker restarts. So it is explicit,
on the Agent: `workers: "own"` (default) or `"shared"`. A worker joins
with `agents: "shared"` on a key over every Agent (or some) and serves the
shared Agents in its key's scope, and no others, ever; a task with no
Agent never goes to it. The registry keeps each shared worker's list
current when an Agent is created, switched, archived or restored, and
flushes queued work to it. `create_agent` over MCP defaults to shared,
since an Agent built there has nothing else to run on. Shared workers
hold no connections (a gateway claims its connections once, at join).

A shared Agent's subagents get only the worker tools their definition
names, by name or pack (decided 2026-12-17). The tool policy's open
default offered every tool the serving workers had, and a shared worker
serves every opted-in Agent: demo-bot's Q&A subagent was offered the
Google pack, which acts on the caller's own sign-in. On a shared Agent
the policy is always an allowlist, and `"mode": "open"` is ignored.
Agents on their own workers keep the open default: those tools are the
Agent's own.

### Tools loaded on demand (proposed 2026-12-16)

Every allowed tool's definition went to the model on every step. pls's
manager has 127 tools, about 24k tokens of its 32k-token fixed prompt.
With `"load": "on_demand"` in a subagent's tool policy, the model gets the
built-ins, the tools or packs in `always_loaded`, and a `find_tools`
built-in whose description lists every other tool by name, grouped by
pack. It loads definitions by name, pack or search, and they are offered
from the next step for as long as the load stays in the history it is
sent. Core, not the worker, so it works with every provider. Loading
changes the tool list, which is the front of the provider's cache prefix,
so a load costs one cache miss: hence one call for everything a task
needs, and `always_loaded` for what nearly every turn uses. Anthropic's
own tool search (`defer_loading`) keeps the cache, but needs the worker to
carry its server-tool blocks through the history; a later step.

### Secrets stay in core; tools get stand-ins (proposed 2026-12-16)

Workers held every API secret themselves. Now a credential lives in core
(encrypted, Agent-scoped, with the hosts it may go to), a tool task gets an
encrypted stand-in per credential its subagent names, and the gateway route
`/gateway/<host>/...` swaps the secret in on the outbound request. Swap by
substitution, not per-API injection rules, so any client works by changing
its base URL and key. Checked on every call, so delete and rotate take
effect at once; every call is a `credential_used` event on the run. The
gateway relays bytes only, so the orchestrator still runs no tools. OAuth
credentials resolve the run's person's own token at call time. See
`docs/credentials.md`.

### Pause, spend caps and a loop guard per Agent (proposed 2026-12-16)

Cancelling one run does not stop an agent; it wakes on its next trigger or
message. **Pause** is per Agent and lives in core, since self-hosters need
it as much as Cloud: runs under way are cancelled, new runs are refused
(`agent_paused`), schedules skip, hook deliveries are held and connection
messages queued until resume. Resume delivers what waited and replays no
skipped schedule.

**Spend caps** are dollars per UTC hour and UTC day, checked before each LLM
call from the same usage and prices as `/costs`. Dollars rather than tokens
because that is what a team budgets and models differ ~40x per token; a
model with no price is not counted, and the Agent page says so. At a cap
the run fails with `budget_exceeded` and the Agent pauses until the window
ends. This replaces the "descendant budget" idea: a cap per Agent covers
every subagent and sub-run in it.

The **loop guard** fails a run with `loop_detected` when it makes the same
tool calls with the same arguments five steps in a row
(`config :norns, :loop_guard_repeats`); `max_steps` still caps length.

### Agents ask each other through grants (built 2026-12-16)

One Agent can ask another with the `ask_agent` built-in: `launch_agent`
across Agents, at one of the target's declared `doors` (definition field:
name -> subagent), and only through a row in `agent_grants` (from Agent, to
Agent, door, optional expiry) that the target's key or dashboard created.
No grant, an unknown Agent, an archived one, an expired grant: all read as
`no_grant`, so an asker can't probe what exists, and nothing reaches the
target. The door's run starts in a conversation of its own, with caller kind
`agent` via `ask` (asking Agent slug and door on it), acting for the asking
run's principal. The parent parks like a launch; replay reattaches. Each ask
has a deadline (default 4 hours, max 7 days) stored on `subagent_launched`,
so a resumed parent keeps it; past it the parent hears `ask_timed_out` and
the door's run is cancelled. A door's run that is cancelled (its owner or
worker said no) is `ask_declined`. `ask_agent` is the first opt-in built-in:
leaving `builtins` out does not offer it. Native, not Google A2A; same
account only for now. Cross-account grants (the coworker door) come later.

### Runs know who they act for (decided 2026-12-16)

A run's `origin` mixed what core verified with labels clients supplied, so
nothing could trust it for access decisions. Each run now gets a `caller`
stamped by core from verified facts only (key, connection sender, trigger,
parent run), with kinds `person`, `agent`, `trigger`, `api`. Launched runs act
for their parent's principal, so delegation can't launder a colleague's
request into the owner's. Workers see it on every task. Per-caller tool rules
on the subagent definition (`caller_rules`, `owners`) are the third bespoke
policy check, so this is where the generic pre-dispatch hook
(`Norns.Subagents.Policy`) got built: allowlist and caller rules run through
it in order. Not in v1: API callers asserting a person (a trusted backend
speaking for its signed-in user), and interjections from a different sender
joining a run (in a shared channel `shared: false` already covers that).

### Outcomes are events on the run (built 2026-12-16)

How a run turned out is recorded after the fact as an `outcome` event in the
run's own log (label, optional score where higher is better, note), through
`POST /api/v2/runs/:id/outcomes`, the run page, or feedback on the agent's
messages in a connection. Events rather than a table, so the history tools
search them with the rest of the log and replay ignores them. A run's
newest outcome is what lists filter and sort by. The base for evals later.
See `docs/outcomes.md`.

### Memory is search over the run log (proposed 2026-12-16)

Subagents remember by searching their Agent's own run log rather than
through a separate memory store: `history_describe`, `history_search`
(Postgres full text over messages, replies, tool calls and results) and
`history_query` (structured JSON queries with filters and counts; raw SQL
deferred until agents need it). The log is already
complete and immutable, so nothing has to decide what is worth writing
down. Following Hatchery's finding that agentic search over raw logs beat
specialised memory systems. See `docs/history.md`.

### Connections: shared channels, routed by core (decided 2026-12-13)

Messaging identities (a Slack workspace, a Telegram bot, a number) are
Account-level **connections**, and an Agent routes from one by naming it in
a channel of its definition. Core does the routing, replies, `ask_human`
relay and busy queue that every bridge rebuilt; listeners run in gateway
workers, since the orchestrator never executes. Chosen over a
forward-only gateway because the reply loop was the part each agent
rewrote. Secrets are encrypted in core and handed only to the holding
gateway. Slack first; Norns Cloud adds a hosted gateway and its own provider
apps as the paid part. See `docs/connections.md`.

### Account, Agent, Subagent (decided 2026-12-10)

The nouns change, tables included: a tenant is an **Account**, a realm is
an **Agent**, and what was an agent is a **Subagent**. People, and Claude
building agents over MCP, think of the product (Fulla, GoodHype) as "the
agent"; a realm was already that unit (front doors, keys, costs,
isolation), so it takes the name, and the units inside it become
subagents, entry points marked.

`/api/v2` replaced `/api/v1` in one deploy, with no overlap: every caller
(SDKs, nornsctl, the apps) moved the same day. `PUT /api/v2/agents/:agent`
is the one-call definition push; subagents stay flat at `/subagents/:id`
so callers moved by renaming paths. The migration also dropped the
tenants' legacy `api_keys` map, the unused `memories` table and
`agents.status`. Built-in tool names (`launch_agent`, `list_agents`), event
types and the `model_config` `subagents` policy key did not change: they
are what models and stored runs already say.

### Archiving stale agents (decided 2026-12-11)

Deleting an agent that ever held a subagent archives it instead, with all its
subagents, because its runs are the log. Archived agents and subagents leave
lists and counts; runs, costs and definition versions stay. An archived
subagent's name is free for other agents (so a fork like pls can take over
Fulla's names), and pushing an archived agent's definition brings it back.
The dashboard has an Archive button on the agents list and on each subagent.
Archived ones stay viewable ("show archived" on the agents list, an
"Archived subagents" list on each agent page) and have a Restore button;
restoring an agent brings back the subagents archived with it.

### The pause that didn't take (recorded 2026-11-16)

The pause below never really happened. The month after it brought 22
commits: serverless workers, run webhooks, cancel, round-robin dispatch,
Postgres leases for multi-node, gard-bound runs reaching no-gard tools,
gard-scoped API keys. All of it came from building Fulla, egdir and the
coding environments, which is the pause's own resume condition.
Development is active.

New work is filtered by: does it serve an agent we run, or teach us
something about harnessing agents? The items parked for an outside adopter
stay parked until we pick one up. Don't bend an agent to fit the platform.

### Slowing down (decided 2026-10-14; never really took, see above)

Active development on the roadmap is paused. The hosted instance keeps
running, Mimir and sleipnir keep using it, and bugs in a running system
still get fixed. New work is filtered by one question: does Mimir or
sleipnir need it?

Parked: D0–D5, chains, P2a, tenant self-serve, E1–E4.
`plan-differentiation.md` carries a parked header; its two durable findings
are the gard-is-a-runner split and the private-network exposure. A docs
site and a community channel are also deferred; GitHub Discussions is the
contact point.

Resumes when building agents keeps leading back to the runtime, or when an
external user needs something that is parked.


### Pure orchestrator — no execution
- Norns is a state machine and event log. It never makes LLM calls or executes tools.
- All execution happens on workers. You need a connected worker to do anything.
- Built-in tools (wait, ask_human, launch_agent, list_agents) are intercepted by the orchestrator, never sent to workers. All other tools are worker-provided.
- The orchestrator's job: dispatch tasks, persist events, manage state, crash recovery.
- Purity means the orchestrator never touches the outside world — no credentials, no user data, no third-party APIs. Reading/writing the runtime's own state (runs, defs, events) does not break it; holding a Slack token would.

### Content is opaque (decided 2026-09-09)
- The data-plane half of purity. The orchestrator routes on the **envelope** (roles, kinds, tool names, tool-call ids, steps, usage, stop reasons, error classes, agent and gard ids) and never reads, transforms, or generates **content** (message text, tool arguments, tool results, system prompts, questions and answers, run output). A content position holds a string, a structured map, or an opaque block a worker encrypted with a key core does not hold — and core treats all three the same: store, forward, never look inside. `Norns.Runtime.Content`; the conformance suite is `test/norns/runtime/opaque_content_test.exs`.
- Why: the coding harness puts source code in the event log, and "we cannot read your log" is only credible if core never needed to. Writing the rule down before compaction and chains land is what keeps them from growing content reads; the audit that made it true was eight small fixes (`plan-harness-e2e.md`).
- Consequences: workers compose the system prompt (`summary` and `date` ride in the task envelope), report `final_output`, elide old tool results, and render every result core resolves itself from a `kind` plus envelope `data` — `Norns.TestWorker.Format.render_message/1` is the reference. What stays plain and core-written: diagnostic error text on `run_failed`/`retry` and the registry's `worker disconnected`, none of which carries tenant content. `runs.output` is still a string column; a block lands there JSON-encoded until encryption ships (E2).

### Compaction is an LLM task (decided 2026-09-09)

Long-running agents outgrow the context window; the sliding window drops
history and the SDKs' 200-character elision of old tool results was a
stopgap that hurt coding sessions most. Compaction folds the older history
into a summary, and it is built as an ordinary LLM task (`purpose:
"compact"`) so core never reads the messages or the summary: the worker
writes the prose, core stores the block, and the same path works on
encrypted content. The trigger is `context_policy` on the def, on the
input-token count the last response reported (envelope). The event is
`context_compacted` (dropped, kept, summary, usage) followed by a checkpoint
whatever the policy, so replay from either restores the summary. The
summary is also stored on the conversation and rides in every later
`llm_task` envelope, which is the mechanism the conversation `summary`
column had waited for. Rejected: compacting in the SDK (every worker would
re-implement it, and the log would not show it); a core-side summariser
(reads content, and needs a provider key in core).

### Fork is a checkpoint in a new run (decided 2026-09-09)

`POST /runs/:id/fork` (`plan-coding-agent-runs.md` Phase F) is built on
what replay already does: rebuild the history up to a step, then write it
as the first checkpoint of a new run and resume from it. No new state
machine path, and any step is forkable whatever the checkpoint policy. The
history a run started from is taken from its first `llm_request`, not the
conversation row, because the row moves on after the run. Forks are
task-mode runs in a fresh conversation on the parent's gard; overrides
clone the def into a variant agent because the process re-reads its def
every step. Rejected: overrides on the run row (the process would ignore
them), and appending a fork to the parent's conversation (it would corrupt
the parent's history).

### Sleipnir is the tool (decided 2026-09-09)

The harness product is one command in your repository that is both the
worker (tools and model calls on your machine) and the client (the
sessions you look at), with the loop in Norns: pi's experience with pi's
loop replaced. Two processes to install and start was the usability gap.
Language: Python with Textual, because the worker and the SDK already
exist in Python, the worker loop and the TUI share one asyncio process,
and a week of use will change the design more than the language will;
`uv tool install` is close enough to a binary for the developers it is
for. Rust (single static binary,
in-process sandboxing, Codex's path) is the decision to revisit after H4,
and only as the whole shape: a Rust sleipnir absorbs the worker, and the
Python one becomes the reference and library path. Rejected: growing
`nornsctl chat` into the client (nornsctl is the operator tool; the
client is a daily driver for a different audience), and a Rust client
alone (a fourth language to draw text).

### Tools are infrastructure, agents are configuration
- Workers are the tenant's long-lived capability layer (the Slack worker, the DB worker), maintained like services.
- Agents are cheap, disposable data: prompt + model + tool selection + triggers, created and tested entirely through the API.
- The agent builder composes existing tools by default and only falls back to generating worker code (from templates) when a capability is missing. See `plan-agent-builder.md`.

### Triggers are Norns data
- Cron schedules and inbound webhook mappings live in Norns tables, managed via API — not in worker repos. Composed agents have no repo.
- Connector workers (Slack, Discord — anything needing credentials or a persistent connection) stay outside core. The line: if it speaks HTTP to us, core can receive it; if we must hold credentials or a connection, it's a connector.

### The fork: own the provisioner (decided 2026-08-08)
- The managed product includes compute (managed gards), not only the runtime. Fabricated workers need somewhere durable to run.
- The orchestrator stays pure — the provisioner is a separate product, per `gards.md`.
- Durable MCP → custom workflows is parked, not dead.

### The cloud boundary (decided 2026-08-10)
- The builder is an agent — it makes LLM calls and runs a loop — which is exactly what the orchestrator must never do. It cannot live in core without breaking purity. Structurally it is a client of the API: read the tool catalog, write defs, send test messages, read events.
- Open-core split: **core (OSS)** is the runtime plus the primitives — tool selection, triggers, webhooks, tool catalog, gard registry. Each is independently useful; none is builder-only. **Cloud** is the builder (run as an agent on Norns with a cloud-operated worker), the provisioner, managed gards, and managed connectors.
- Cloud is the hosted form: nothing to run yourself. Sharpened 2026-08-14: core ships *complete primitives* plus a documented self-host path (templates ship a Dockerfile; `docker run --restart unless-stopped --env-file .env` is the documented recipe) — no core capability is withheld. Volund, the operational layer on top of those primitives, is a cloud product (see below).
- **Managed connectors are the provisioner's first product.** A connector worker needs none of the hard parts of the coding-agent workload — no snapshots, no tunnels (Socket Mode is outbound), no code extraction. It is "run this container with these env vars, restart it if it dies": the provisioner's minimum viable form, answering a pain that exists before any builder does. Coding-agent gards come after. *(Corrected 2026-08-14: connectors run as no-gard workers — see below.)*

### The provisioner's unit is a deployment (decided 2026-08-14)
- Earlier framing had connectors as the first *gard* workload. That was wrong: dispatch is gard-strict in both directions, so a gard-bound connector's tools would be invisible to ordinary no-gard runs — the opposite of a tenant-wide capability layer. Connectors are supervised **no-gard** service workers; gards are for workloads needing filesystem affinity (coding agents).
- The provisioner is named **`volund`** (separate Go repo, **proprietary — decided 2026-08-14**) — Völundr the master smith, anglicized the way *garðr* became *gard*. The *interface* it programs against (gard API, claim tokens, worker registration, workers endpoint) is open and documented in `gards.md`, so anyone can build their own provisioner; volund itself — the CLI and drivers — is closed. *(The control plane was originally slated for volund too; relocated to the cloud app 2026-09-03 — see § The control plane is Elixir, in the cloud app.)* It manages **deployments** — name + image + secrets + workload shape — with a gard as an optional per-deployment property, not the unit itself.
- MVP shape: thin stateless CLI over Docker; `--restart unless-stopped` is the supervisor, no daemon. Secrets read from `--env-file` at `up`, baked into container env; state file remembers the env-file path, never values; nothing secret goes to Norns. Driver interface (`docker` now, `fly`/`firecracker` later) so the managed service is a control plane over the same interface, not a rewrite.
- Phasing: P0 connectors (`up`/`down`/`list`/`logs`/`restart`), P1 gard workloads (`up --gard`, workspace copy-in, code extraction, port mapping), P2 managed (control plane, prebuilt images, tunnels, snapshots, billing).
- Prerequisites in existing repos: `GET /api/v1/workers` (expose `WorkerRegistry.connected_workers/1` over REST so `list` can join container state with worker-connected state) and the Python SDK serial-task fix (24/7 connectors are the workload it bites). *Both shipped 2026-08-15 (workers endpoint; SDK 0.3.1).*

### LLM dispatch is gard-strict too (decided 2026-08-16)
- Phase 1 shipped tool dispatch gard-strict but LLM dispatch unfiltered — any `:llm` worker served any run, on the theory that LLM calls are stateless. Volund P1's first E2E surfaced why that's wrong: a lone gard deployment silently served *other* runs' LLM calls **with its own API key** (credential leakage as billing surprise), and a plain run against a gard-only fleet half-served — LLM succeeded, tools queued forever — instead of queueing whole. LLM tasks now carry the run's gard and match strictly, same as tools; queued LLM tasks flush gard-aware. Consequence: gard deployments must be LLM-capable (the SDK worker always is), and a run's entire execution — LLM and tools — lands on one worker: the deployment *is* the execution context.

### A gard-bound run reaches the no-gard workers' tools (decided 2026-10-21)
- Strict-both-ways dispatch made a gard an island: a run bound to a gard could call only that gard's worker's tools, so the tenant-wide service workers that the 2026-08-14 correction says "serve every run" served every run except the ones in a gard. Fulla hit it first — the manager cannot live in a box with a shell because its confirm cards, timers and people tools are served from outside any gard, and the only way around was a sub-agent hop per piece of work (issue #56).
- A gard-bound run is now offered its gard's workers' tools plus the no-gard workers' tools, the gard winning a name collision. The resolution happens where the list is composed (`available_tools`, each `Tool` tagged with the gard it will dispatch to), and the agent process dispatches each call on its tool's gard; the registry and the queue flush stay strict. Done in the registry instead — "gard worker first, no-gard otherwise" at dispatch time — a gard's `read_file` would silently land on a service worker with the same name while the gard's worker was reconnecting; with the tag it queues for its gard. A no-gard run is unchanged and never reaches a gard's tools. LLM dispatch stays strict in both directions, since that is what keeps a gard deployment's LLM key from serving other runs.
- Rejected: an agent bound to two gards. It needs a second claim, a second registry entry and a rule for which gard a tool goes to, and still leaves the tenant-wide workers unreachable from any gard.

### API keys scoped to a gard worker (decided 2026-10-21)
- Every key in a tenant had equal power. A worker in a gard needs a key to join, and a command the agent runs on that machine as the worker's user can read it from `/proc/<pid>/environ` — stripping it from the command's environment does not help. So a shell worker in a gard held a key that could create runs, read every conversation, redefine agents and message any agent in the tenant, and the only mitigation was a second tenant whose key was cheap to lose, which `launch_agent` cannot cross (issue #55).
- A key may now carry a scope (`Norns.Tenants.ApiKey`, its own table; the tenant's full keys stay in `tenants.api_keys` and behave as before). `POST /api/v1/api_keys` with a tenant key takes `{name, scope: {kind: "worker", gard_id, capabilities}}` and returns the token once. The key opens the worker socket and joins with capabilities no wider than its scope, claims only its gard (claim token still required), serves tasks and delivers results; every REST route answers 403, the agent socket and the dashboard session do not recognise it at all. `DELETE /api/v1/api_keys/:name` revokes; a channel joined on the key is told and closes, a socket opened on it before the revocation cannot join; destroying the gard revokes its keys. Reading the key from inside the gard now gains an attacker the ability to serve tools into a gard they are already in.
- Scopes are an enum of one. Read-only and def-write-only keys for a hosted builder (the cloud-readiness item) are the next members; the shape — a `scope` map on the key, checked where the scope's one capability is exercised, refused everywhere else — is meant to take them. Related: #53, agent definitions scoped to a gard, the other half of a gard being a real boundary.

### The control plane is Elixir, in the cloud app (decided 2026-09-03)
- The managed product's control plane is **not** a Go service in the volund repo. It lives in the private `norns-cloud` Phoenix app, which depends on `norns` core (git/path dep), mounts core's router, and adds its own contexts, migrations, and LiveView pages: deployments, secrets, reconciler, billing, builder. Same Postgres, extra tables, one deploy. Core stays what a self-hoster and local dev run; cloud is core plus the closed modules. Not a fork, not a compile flag in the open repo.
- Why: "easy to host" is not the axis — Go is the easiest thing to host. The control plane is long-lived, stateful service logic: Ecto records, an Oban reconciler, Cloak-encrypted secrets, a LiveView dashboard, tenants and auth that already exist. Building that in Go rebuilds the framework in a second language and puts an API boundary between the dashboard and the thing it manages.
- Volund stays Go and stays a CLI: the local dev tool, the self-host operational layer, the reference client for the open contract, and the Docker driver. Short-lived, shells out to Docker, static binary — exactly Go's shape. `list --json` / `status --json` (2026-09-03) is its machine-readable seam; the cloud app's deployment record takes the same shape.
- Consequences: the control plane calls core contexts in-process (gards, worker registry) — no tenant API key, so API key scoping leaves the P2a critical path (it stays a cloud-readiness item for the builder, a real external client). Because the cloud app deploys to Fly and cannot shell out to Docker on another host, the **first managed driver is Fly Machines**, called from Elixir over Fly's API — no fleet, no host agent, machines are the hosts. The Docker driver in volund is the local/self-host story; a per-host agent mode of volund is the fallback if raw VMs are ever preferred. The driver contract (build/pull/up/down/restart/status/logs/copy-out) exists in two languages; it is seven small methods and the Docker one is tested, so that cost is accepted.
- **Secrets exception, stated explicitly.** "Norns never sees user data or secrets" remains true for core. The cloud app's secrets context is the single exception: cloud-owned tables, encrypted at rest with a KMS key, write-only from the customer, decrypted only at machine start. Hosting a worker means holding its secrets — unavoidable, same as every hosting platform — and the self-host path stays the escape hatch for tenants who can't hand them over, since core never needs them.

### Workers own everything
- Workers hold API keys, database credentials, tool implementations.
- Workers connect outbound via WebSocket — works behind firewalls, no public endpoints needed.
- Norns never sees user data or secrets.
- Provider-neutral LLM format — the worker translates to/from whatever API it uses.

### Inspired by Temporal
- Worker/client split matches Temporal's model.
- Orchestrator manages workflow state, workers execute activities.
- Built for AI agents specifically — conversations, tool dispatch, LLM checkpointing.

### Multi-tenancy
- Every table has `tenant_id` (NOT NULL, FK).
- Agent names unique per tenant.
- API keys per tenant.
- Workers scoped to tenant.

---

## Implemented

### Steer mode: input policy per conversation (decided 2026-12-14)

A person who sends three messages in a row got three runs, each answering
one message, often with replies stale by the time they landed. GoodHype
worked around it in the app: batch messages that arrive together, cancel
the in-flight run through the cancel endpoint, drop replies from runs that
were superseded. That belongs in core, beside the conversation's one process.

`queue` (refuse or interject, as before) stays the default. `steer`
supersedes the run under way and starts one with everything unanswered;
`interrupt` supersedes it and starts nothing. `superseded` is a run status of
its own, not a `failed` with a code, because nothing went wrong and a client
waiting on the run should not report an error. Safety mid-step: tool calls
already with a worker are waited for (a booking that happened must be in the
history), an LLM call in flight is abandoned and its usage logged when it
returns (paid for once, delivered never). A debounce window turns a burst
into one run. See `docs/architecture.md`.

2026-12-23: a cancel and an LLM task timeout abandon a call in flight the
same way. The late answer is logged on its run as an `llm_response` marked
`late` (`cancelled`, `timed_out`, `superseded`). Only its usage, the model
(the one it was sent to when the worker does not say) and step are kept,
never its words or calls: a late compaction answer is a summary of the
history, and run views would show it as the model's. It counts toward cost
and the run's token columns once, and replay leaves it out of the history. A
timeout now clears the pending call before the error is handled, so
`retry_last_step` actually retries instead of leaving the run `running`
with no timer.

### Realms and realm-scoped keys (decided 2026-12-08)

A tenant was the only isolation boundary, so every new agent shared
visibility, sub-agent launch and webhooks with Fulla, and every key had the
tenant's full power. Realms sit between tenant and agent: agents and runs
belong to one, sub-agent built-ins and run webhooks stay inside it, and an
`api` key can be limited to some realms. Workers and gards stay
tenant-wide: realms are about who sees what, gards about where tools run.
Every tenant has a `default` realm holding everything that existed before.
The tenant's map keys moved into `api_keys` so they can be revoked, and a
`/realms` dashboard screen creates realms and mints/revokes keys. See
`docs/agents.md`.

### Durable agent process
- Agents run as GenServers under DynamicSupervisor.
- States: idle → awaiting_llm → awaiting_tools → idle (or waiting for human input).
- Every step persisted as a RunEvent before the next step executes.
- State reconstruction from event log on crash recovery.
- Orphan recovery on boot resumes interrupted runs.

### Orchestrator/worker split
- Agent process dispatches all work via WorkerRegistry.
- LLM tasks: `dispatch_llm_task` → worker calls LLM API → returns neutral response.
- Tool tasks: `dispatch_task` → worker executes function → returns result.
- Agent is never blocked — always responds to status queries, stop, messages.
- TaskQueue holds tasks when no worker is connected, flushes on reconnect. A call no worker takes within the 5-minute step timeout goes back to the model as an error result and is taken off the queue, so the run carries on (since 2026-12-22; it used to fail the run). A call a worker did take and never answered still fails the run, since it may have happened.

### Linear storage, delta dispatch (decided 2026-10-16)

A run's storage and its traffic both grew with the square of its length.
Every `llm_request` wrote the whole message list into Postgres, and so did
every `checkpoint_saved`, by default on every tool call; every `llm_task`
carried the whole list to a worker that had seen all but the last two
messages one step earlier. None of it was a design choice anyone would
defend. Replay read the messages from the *first* request only, and
loaded every event of the run before it even looked for a checkpoint, so
the snapshots saved no read — only an in-memory fold.

Three changes, no new state-machine path. `llm_request` carries `messages`
on a run's first request (the opening history, which the conversation row
cannot stand in for: it moves on after the run and at compaction) and the
count after that. `checkpoint_saved` is a marker — step, count, summary —
and replay folds from the opening history; a checkpoint that does carry
`messages` (a fork's opening one, or any written before this) is still
honoured as a snapshot, so old logs replay unchanged. On the wire, a
worker that joins with `features: ["message_cache"]` keeps the list it was
last sent per run, and while the same connection serves the run core sends
`messages_delta: {base_count, drop, append}` instead (`HistoryDelta`). The
only invalidation is the worker's: a delta against a base it does not hold
gets `message_cache_miss` back and core resends in full at the same step,
no retry counted. Core never has to know why a worker forgot.

Rejected: moving the loop into the worker (saves the most bytes, costs the
orchestrator/worker split); and having the registry alone decide when a
delta is safe, since eviction is the worker's business and a miss protocol
is cheaper than being right about another process's memory.

What remains quadratic: nothing in the log. The conversation row is
rewritten whole at compaction and run end, which is O(n) per run, not per
step. A `context_policy` bounds n besides.

### The window drops in chunks (decided 2026-11-20)

The sliding window kept exactly `context_window` messages, so once a
conversation was longer than its window every appended message pushed one
out of the front. A provider's prompt cache reads back an unchanged prefix
and nothing else: the front moved on every call, so every step of every run
wrote the whole history to the cache again and read none of it. Measured on
Fulla's manager over a week (784 calls, window of 50): in 102 of the 161
runs with three or more calls the cached read did not move by a token from
step to step, and those later steps were half of all cache writes.

The window is now a floor. It keeps at least `context_window` messages and
drops half a window at a time (`Norns.Agents.ContextWindow`), so a call is
sent between one and one and a half times the window and the front holds
still for half a window of messages. No new setting: the chunk follows from
the window. Rejected: keeping the window as a ceiling and dropping below it,
which would hand an agent as little as half the history its def asked for.

### Idempotency reaches the worker (decided 2026-09-13)

The keys had been computed since gards landed and nothing had ever read
one. `Idempotency.context/4` looked the tool up in `agent_def.tools`, which
holds the tools handed to an agent directly and not the ones a worker
advertises — so for every tool sleipnir has, the lookup missed, `side_effect`
came out false and the key came out nil. The key was also only computed when
`log_calls?` was true, which is to say never on the resume path, which is the
only path where it matters. And `dispatch_task` did not put it on the wire.
No SDK read it; nothing anywhere produced the `tool_duplicate` event that
core validates, replays, counts in `TraceSummary` and renders in `RunLive`.

`CLAUDE.md` said "skip on replay" and the Python SDK's README said "Norns can
enforce idempotency on replay". Both were false.

Now: the tool is resolved through `Tools.Catalog`, so a worker's declaration
is what decides; the key is computed on every dispatch including resume; it
rides on the task; and a worker that reports `duplicate` gets a
`tool_duplicate` event written before its `tool_result`, with
`original_event_sequence` filled in when core can point at the earlier result
(usually it cannot — the call was re-dispatched precisely because the first
result never landed, which is why that field is now optional).

The worker half is in Python SDK `_handle_tool_task`: a bounded record of
completed keys, failures not remembered. Superseded in part by
§ A lost tool call is re-dispatched below, which is what made any of it
reachable.

### A lost tool call is re-dispatched (decided 2026-09-22)

`reclaim_worker_tasks` used to tell the agent its tool had failed —
`worker disconnected` as the tool result — with a comment claiming the retry
policy would re-dispatch. Nothing did. Watched end to end on a live run: the
model reads the error, retries, and that retry is a *new* call at a new step
with a new idempotency key. No worker can recognise it, so the side effect
happens again. The keys we compute so carefully protected nothing, because
the case they exist for was the one case that never produced them.

Now the call itself is handed on — same task id, so the waiting agent's
bookkeeping still matches; same idempotency key, so a worker that already
ran it can say so. No worker free, it queues and flushes on connect, which
is what already happened to LLM tasks and is why a killed worker never
stalled a run. Capped at three attempts total, after which the agent is told.
Reclaim on re-registration runs after the new incarnation is in the registry,
so its predecessor's work goes to it rather than queueing behind a worker
that is already here.

The worker's record of completed calls is on disk from Python SDK 0.8.1
(`NORNS_STATE_DIR`), since a memory that dies with the process is no use for
the failure it guards.

**What this still does not give you, and nothing local will:** the record is
written after the handler returns, so a worker killed between the effect
landing and that write remembers nothing, and the re-dispatched call runs it
again. Recording first only moves the hole. This is at-least-once with a
strong duplicate suppressor, not exactly-once, and the README caption and
architecture doc now say that rather than implying otherwise. Where twice is
unacceptable, the key has to reach a destination that dedupes on it.

Found by building a scripted worker and killing it with `-9` at three
different moments. Every claim in this entry was watched, not reasoned about;
the previous version of this entry was reasoned about, and was wrong.

### No worker code in the orchestrator (decided 2026-09-13)

Purity was a rule about runtime behaviour; it was never true of the tree.
`lib/` held a whole worker in miniature: an LLM dispatcher and its fake, the
neutral ↔ Anthropic translator, a tool executor with remote dispatch, a
registry of locally-executable tools, and a `handler` function on the tool
struct. None of it ran in production — `Norns.LLM` had no caller outside its
own tests, `Tools.Executor` was reached only from `test/support`, and
`Tools.Registry.register/1` was never called by anything, so the catalog
concatenated an always-empty list. The one place `handler` was load-bearing
was `WorkerRegistry.available_tools/2`, which had to fabricate
`fn _ -> {:error, "remote tool — use dispatch"} end` to satisfy the struct's
`@enforce_keys`.

It was there because core was written before any worker existed and had to
prove itself against something. That something is a test worker, so it now
lives with the test worker: `Norns.TestWorker.{LLM,Format,Tools,Tool}` under
`test/support/`, compiled only in `:test`. Deleted outright: `Norns.LLM`,
`Norns.LLM.Behaviour`, `Norns.Tools.Behaviour`, `Norns.Tools.Registry`, and
`test/norns/llm_test.exs`, which asserted that a fake returns what you
scripted it to return.

`Norns.Tools.Tool` now carries name, description, schema, source and
`side_effect?` — what a model needs to choose a tool and a client needs to
show one — and no handler, because the orchestrator has nothing to execute.
Two places that used to insist on the struct now match on shape
(`Tool.to_api_format/1`, `Idempotency.side_effecting?/2`), so a worker may
hand core its own richer tool representation.

Consequence to keep: a reference implementation in `lib/` reads as product.
The SDKs are where a real worker's translation and execution live; the test
worker is the reference core tests against, and it is test support.

### Provider-neutral LLM format
- Tool calls: separate `tool_calls` array with `arguments`, not Anthropic content blocks.
- Tool results: `role: "tool"` messages with `tool_call_id`, not content blocks in user messages.
- `finish_reason`: `stop` / `tool_call` / `length` — not Anthropic-specific values.
- `Norns.TestWorker.Format` translates neutral ↔ Anthropic at the worker boundary.

### Conversations
- Task mode (default): each message starts fresh.
- Conversation mode: persistent history across runs, identified by external key.
- Sliding window context management.
- Multiple concurrent conversations per agent.

### Runtime contracts
- All events versioned (`schema_version: 1`) and validated before persistence.
- 5-class error taxonomy with deterministic retry policy.
- Idempotent side effects via deterministic keys.
- Failure inspector: error_class, error_code, retry_decision, last checkpoint/event.
- Replay conformance test suite.

### API + Dashboard
- REST API with bearer token auth, returns run_id from send_message.
- WebSocket channels for real-time events and worker connections.
- LiveView dashboard: agent list, agent detail with config editing, run timeline with event details, cancel/retry buttons.

### SDKs
- Python SDK: worker (`Norns`) + client (`NornsClient`). Published to PyPI.
- Elixir SDK: worker (`NornsSdk.Worker`) + client (`NornsSdk.Client`). Published to Hex.

### Multi-agent orchestration
- Built-in `launch_agent` and `list_agents` tools.
- Child agents launched via PubSub, tracked in `pending_subagents` (keyed by child run id).
- `subagent_launched` event type with replay support.
- Agents can discover and delegate to other agents within the same tenant.
- Run lineage: `parent_run_id` + `depth`, `max_depth` recursion bound (not a cost control).

### Human in the loop
- Built-in `ask_human` parks the run durably in `:waiting`; `POST /runs/:id/reply` (or `reply_to_human`) resumes it.
- `waiting_for_user` event + broadcast lets any surface (dashboard, connector, client SDK `wait=True`) relay the question and the answer.
- `POST /runs/:id/cancel` (decided 2026-10-16) stops a run from outside: the owning process fails it with `error_code: cancelled` through the same path as any other failure, so the broadcast and the run webhook fire, and then goes idle, keeping the conversation. The dashboard button used to terminate every process of the agent and write the failure by hand, which fired no webhook; it now calls the same `Norns.Runs.Cancel`. A dispatched task is not recalled: workers own execution, and the stale result is dropped on return. A task still queued for an absent worker is dropped from `TaskQueue` on cancel, and a flush never hands out a task whose owning process is dead, so a cancelled or crashed run's tool call is not carried out when the worker arrives. Any failure mid-step first settles the assistant's open tool calls with error results (`kind: unanswered`), because a history with a `tool_use` and no `tool_result` is refused by the provider on the conversation's next turn.

### Subagent allowlists
- `Norns.Agents.SubagentPolicy` — per-agent authorization for `launch_agent` / `list_agents`, with audit events. Defaults open; existing agents unaffected.
- Phase 1 of `plan-subagent-allowlists.md`; phases 2–3 remain proposed.

### Per-agent tool selection
- `Norns.Agents.ToolPolicy` — per-agent allowlist of worker-provided tools, parsed from `model_config["tools"]` (same shape and defaults philosophy as `SubagentPolicy`). Defaults open; existing agents unaffected.
- Enforced twice: the allowlist filters the tool list advertised to the LLM, and dispatch rejects a call outside it (error result back to the model, `tool_call_denied` audit event). Built-ins are exempt — `launch_agent`/`list_agents` are governed by `SubagentPolicy`.
- Built-ins have their own list, `builtins` (decided 2026-11-25, #54): absent offers all six, a list offers only those named, `[]` none. It is enforced at the same two points — the catalog drops a withheld built-in and dispatch checks the policy before built-ins are intercepted, answering a call to one with `tool_call_denied` (`reason: builtin_withheld`). A withheld name stays reserved, so a worker tool can't take its place. This moves the withholding Fulla did in its worker (`wake.WITHHELD`) into the definition core enforces. `launch_agent`/`list_agents`, when offered, still answer to `SubagentPolicy`.
- The compose-mode prerequisite from `plan-agent-builder.md`: agents can now be assembled from a subset of the tenant's capability layer.

### Cron triggers
- `Norns.Triggers` — `triggers` table (agent, cron, message, optional persistent `conversation_key`), full CRUD at `/api/v1/triggers`, plus `POST /triggers/:id/fire` to test outside the schedule (doesn't consume the scheduled minute).
- Fired by a minutely Oban job (`TriggerScheduler` via the Cron plugin). Dedupe is an atomic `last_fired_at` claim: at most one firing per trigger per matching minute, however many schedulers observe it.
- Runs started by a trigger carry `trigger_type: "schedule"`. Cron expressions validated with `Oban.Cron.Expression` at write time.
- Default is task mode (fresh conversation per firing); setting `conversation_key` opts into shared history across firings.
- A firing never answers `ask_human` (decided 2026-11-06). A trigger that shares a conversation with a chat used to land as the answer to whatever question was open there: Fulla's check-in closed two parked runs with the text "[scheduled] check-in". A `send_message` with `trigger_type: "schedule"` to a parked process is now refused as busy, like a sub-agent launch, and the firing is skipped as it already is when the conversation is working. Skipped rather than queued: a question can stay open for days, and a backlog of timers delivered after the answer is worse than the ones missed. The cost is that an unanswered question silences that conversation's triggers until someone replies.

### Trigger time zones and event triggers (2026-12-07)
- A schedule's cron is read in its own `timezone` (IANA, default `Etc/UTC`, so existing triggers are unchanged). Fulla used to convert local times to a UTC cron with today's offset, so its 7:30 Pacific brief drifted to 6:30 at the November clock change, and following the owner to another zone meant rewriting every cron. Now it is `cron: "30 7 * * *"` and one update of `timezone`.
- The zone database is Postgres's (`pg_timezone_names`, `timezone(tz, ts)`), asked once a minute for the distinct zones in use. No Elixir tz dependency: it would be a second copy of data Postgres already keeps current.
- Event triggers: `kind: "event"`, `event` (a name), optional `event_filter` (top-level payload keys that must be equal). `POST /api/v1/events {event, payload}` fans out to the tenant's matching enabled triggers; the run has `trigger_type: "event"` and its message is the trigger's, with `{{dot.path}}` filled from the payload (or the event appended when it names none). First source: Fulla posting the owner's phone crossing into a new time zone or a named place.
- An event is not a person: like a schedule, a firing into a conversation parked on `ask_human` or busy is skipped and reported as `skipped: [{trigger_id, reason: "busy"}]`, so the sender can retry if it cares. Events go through the tenant API key; `/hooks` stays the per-token door for third parties that cannot hold one.

### Agent constellations: roles and the agent graph (2026-12-10)
- Agents are turning into constellations: an entry-point agent and the sub-agents it launches. We kept the agent as the unit rather than making a realm the "agent": a realm is an isolation boundary (keys, workers, gards scope to it) and one realm can hold several constellations, so folding the two together would force a realm per product surface.
- The graph is read, not configured. Edges come from the launcher's `subagents` allowlist (allowed) and from runs with a `parent_run_id` (observed, with a count). Open-mode agents may launch anyone, which says nothing about intent, so they add only observed edges. Launches never cross realms, so a realm's graph is closed. `Norns.Agents.Graph`.
- Role is derived: an agent with an edge into it is a `subagent`, anything else an `entry_point`. Derived because existing constellations (Mimir, GoodHype) then read correctly with no setup, and the role can't drift from the allowlists. The agent's nullable `role` column pins it for the cases the guess gets wrong: a sub-agent whose open-mode parent hasn't launched it yet, or one also triggered directly. API agents carry `role` and `role_pinned`.
- Dashboard: role badges and a sub-agent filter on the agents list (entry points only by default, `?subagents=1` for all, `?realm=` by slug), `/realms/:id` draws the realm's graph, and an agent page draws what it launches, all the way down.

### A realm is declared in one definition, versioned (2026-12-10)
- Superseding "kept the agent as the unit" above: what users and Claude (via MCP) think of as "the agent" is today's realm (Fulla, GoodHype), so the plan renames tenant → Account, realm → Agent, agent → Subagent in a second phase. This first step keeps today's names.
- Runs record their **origin**: the run that started them (`origin_run_id`, separate from launch lineage in `parent_run_id`), or the trigger, webhook, or API key plus a `source` label. Origin edges join the graph; an agent that a front door also starts stays an entry point.
- `PUT /api/v1/realms/:realm/definition` declares a realm's agents whole. A changed definition becomes the next row in `realm_versions` with a diff; agents and runs record the version. Dropped agents are archived, but only ones an earlier definition declared, so hand-made agents are never touched. Copies of one shape (Fulla's per-group agents) are listed one by one with a shared `family` rather than templated, because each has its own prompt. `channels` name the ways in; schedules and webhooks stay triggers and hooks.

### Gards Phase 1
- `Norns.Gards` — gard registry with server-generated 256-bit claim tokens, atomic claim (one winner among simultaneous claimants), idempotent disconnect marking, soft-delete destroy with active-run guard and worker kick.
- Dispatch is gard-strict end to end: `find_worker` strict equality, `available_tools` gard-filtered, TaskQueue flush matches `{tenant, tool, gard}`. LLM dispatch deliberately unfiltered (no filesystem affinity).
- Gard binds per-run (`send_message gard_id:`), children inherit the parent's gard, resume restores affinity from the run row, idempotency keys include the gard (no-gard keys keep the historical shape, so pre-gard runs replay correctly).
- The disconnect status write runs in an isolated task — a database hiccup must not crash the registry that holds every worker connection.
- REST: gard CRUD (claim token returned exactly once, on create) + ports; workers register ports over their channel, gard inferred from the connection.
- Full surface: `nornsctl gards` commands, `/gards` dashboard page, Python SDK `gard`/`claim_token` on `run()` + `register_port` (fatal vs retryable claim failures distinguished — `already_claimed` retries because a quick reconnect can race the disconnect bookkeeping; bad token/destroyed gard raise instead of spinning).

### Fabricate toolkit (nornsctl repo, 2026-08-11)
- `nornsctl new --template default|slack-bot` — templates as generation targets; slack-bot ships outbound Slack tools with the token held only by the worker.
- Every scaffold ships `AGENTS.md` — the v0 builder: any coding agent dropped into the project learns the scaffold → worker → test message → read events → iterate loop, the tool conventions (docstring is the interface, `side_effect=True` for writes), and the debugging playbook.
- `nornsctl agents message --wait` — the missing loop primitive; terminal-state summary or the parked question with its reply command.
- Found and fixed en route: litellm 1.96.1 ships cp310-only wheels, breaking every fresh `norns-sdk` install on Python 3.11+ — excluded in the SDK (needs a PyPI release) and constrained in the templates until then.

### Inbound webhooks
- `POST /api/v1/hooks/:token` — public ingress that starts a run on the mapped agent (`trigger_type: "webhook"`). The server-generated token in the URL is the credential; unknown and disabled tokens answer identically.
- Provider signatures verified against the **raw body** (cached by a scoped `body_reader` before JSON parsing): `github` (X-Hub-Signature-256), `stripe` (t/v1 with replay bound), `slack` (v0 with replay bound). Constant-time comparison throughout; a signature type requires a secret at write time.
- `message_path` extracts the run message from the payload (default: the whole payload as pretty JSON); `conversation_key_path` keys persistent history per sender, namespaced `hook_{id}_` so hook-derived keys can't collide with client keys.
- Busy conversations return 409 — webhook providers retry non-2xx, which is the desired backoff for free.

### Serverless workers wake, then connect (decided 2026-10-15)
- A serverless worker is an ordinary worker with a wake URL in front of it. Its tools and capabilities are declared in Postgres (`serverless_workers`, `POST /api/v1/serverless_workers`) so the registry can advertise them while nothing is connected. A task with no connected worker queues as before, and Norns POSTs a signed wake (`{"type":"wake"}`, Stripe-style HMAC) to the declaring worker; it connects over `/worker` and the queue flushes to it on join. See `serverless-workers.md`.
- Rejected: an HTTP task transport (POST the task, read the result from the response). It would have been a second protocol — a result callback for anything longer than the platform's request cap, its own timeout and retry semantics, and no `drain`, ports or streaming. Waking the worker reuses everything that exists.
- The worker holds the wake request open while it serves: on Fly, Cloud Run and Lambda an instance lives as long as it has an inbound request, and the outbound WebSocket does not count. Norns holds its side for up to an hour and ignores the response.
- One wake per worker per 30 s cooldown, re-sent while work is still queued and the worker still absent; the queue's stale sweep bounds it. Serverless workers have no gard, same rule as connectors.

### Run webhooks push the three moments a poller waits for (decided 2026-10-16)
- A run parking on `ask_human`, completing, or failing had no outbound signal, so a chat channel relaying questions and outputs had to poll `GET /runs` and therefore stay awake. `run_webhooks` (`POST /api/v1/run_webhooks`) are a tenant-scoped URL plus a subset of `run.waiting`, `run.completed`, `run.failed`; Norns POSTs a signed event at each, Stripe-style HMAC under a once-shown secret. See `run-webhooks.md`.
- Fed from the agent process's single `broadcast/3`, the same call the dashboard and agent channel hear, so there is no second account of what a run is doing.
- Fire-and-forget in a supervised task: no delivery log, no replay. A receiver that misses one reconciles from `GET /runs` on its next wake. Adding a log before a receiver needs it would be speculation.
- The wake and the webhook are the two halves of a fully sleeping deployment: the wake brings a worker up to serve a tool call, the webhook brings a channel up to relay a state change. Fulla is the first deployment with both halves asleep.

### Sub-agent crash recovery
- A resumed parent reattaches to its in-flight child by run id instead of relaunching it — a pending `launch_agent` is a reference to work already underway, not a request.
- Subscribe-before-read closes the completion race; `run_id` rides on every agent broadcast; a parent resumed alone restarts its own orphaned child.
- See `architecture.md` § "Recovering a parent that was awaiting a sub-agent".

### A sub-agent can keep its conversation (decided 2026-09-14)

Every `launch_agent` used to mint a fresh conversation key. That is right for
a read-only explorer and wrong for a coder: sleipnir's team hands one coder a
sequence of assignments in a session, and a coder that forgets the last one
re-reads the tree to find out what it just did. Worse, two launches in a row
started two coders editing the same working tree at once.

Now the child opts in with `model_config["subagent_conversation"]`:
`"per_launch"` (the default, unchanged) or `"per_parent"`, which keys the
child's conversation `subagent:<parent conversation id>`. It is the child's
setting because it describes the child — whether it is safe to run twice is
not the launcher's call. A parent run with no conversation falls back to
per-launch. `Norns.Agents.SubagentConversation` holds it, in the same
parsed-from-`model_config`, permissive-defaults shape as the two policies.

One conversation is one process, and a busy process already refuses
messages, so the second writer is ruled out by what was there: a launch into
a child that is still working returns a `subagent_busy` result
(`data: {"agent_name"}`, `is_error`) instead of the generic
`subagent_launch_failed`. No audit event: nothing was decided, the launch was
allowed and `subagent_launch_allowed` already says so; the kinded result is
the record. Refused rather than queued, because the model can wait for the
launch it already has, and a queue would be a second writer on a delay.

The reuse opened a hole that had been closed only by accident. A message
arriving at a conversation parked on `ask_human` is taken as the answer —
the primary path for chat clients. With per-launch keys no launch could ever
reach a parked conversation. With a reusable one, a parent's instructions
could land as the user's reply to the child's question, and sleipnir asks
permission through `ask_human`. So a `send_message` carrying lineage
(`parent_run_id`, or a depth above zero) to a parked process is refused as
busy, and the question stays open for the human it was put to.

Recovery needed nothing: resume already restarts a child under the key its
run's conversation records, whatever shape that key has. There is a test
that says so.

Sessions: `GET /api/v1/sessions` keeps listing child conversations — a client
drawing a session tree needs them, and a child parked on a question is what
marks its parent session as needing you. Every child key starts with
`subagent`, and the embedded run carries `parent_run_id`. `?subagents=false`
leaves out conversations whose runs all have a parent, for a client that
wants only the top level.

Found while checking the worker side: worker routing never looked at agents.
LLM tasks go to any `llm` worker in the tenant and gard, tool tasks to any
worker advertising the tool in the gard, and the `agents` list in a join
payload is not read at all (the SDK registers agents over REST). A worker
listing several agents already serves all of them; a channel test now pins
that.

---

### Subagents schedule their own follow-ups (decided 2026-12-16)
- `schedule`, `list_schedules` and `cancel_schedule` are built-ins. A schedule is a row in `triggers` with `self_scheduled` set: one-time (`at` / `in_minutes`, new kind `"once"`, fired at its time then disabled) or recurring (`cron` in a time zone). No second scheduler; the minutely `TriggerScheduler` fires both.
- Bound to the conversation of the run that made it, and that run's connection address is copied to `reply_to`, so the follow-up answers in the same Slack thread. `Outbound` now also replies for `schedule` origins that carry a connection.
- The trigger keeps `created_by_run_id`; the run it starts has `scheduled_by_run_id` in its origin, and a one-time follow-up also has the creator as its cause (`origin_run_id`), so it shows in that request's story. A recurring schedule is a standing job and does not.
- Recovery: unique on `(created_by_run_id, tool_call_id)`, so a replayed call finds the schedule it already made.
- A one-time follow-up whose conversation is busy is retried each minute for a day rather than skipped, unlike a cron firing.
- Limits per Agent (`config :norns, Norns.Schedules`): 20 active, 15 minutes between cron firings (checked over the next month of firings), 400 days ahead. Triggers made through the API don't count against them.

### A Norns MCP server (decided 2026-12-16)
- Reverses "Not building: a Norns MCP server" (`plan-agent-builder.md`). Claude in claude.ai and Claude Code should be able to operate Norns directly; nornsctl doesn't reach a GUI client.
- `/mcp` in core: Streamable HTTP, JSON responses, stateless (no `Mcp-Session-Id`, no GET stream). Protocol versions 2025-11-25, 2025-06-18, 2025-03-26 (batches accepted).
- A thin adapter over REST: each tool names an `/api/v2` controller action and runs it in-process with the caller's account and agent scope. A tool can do no more than the same key can through REST, and new REST behaviour reaches MCP for free.
- 2026-12-16 later: MCP also builds and wires Agents (create_agent, connections, routes, grants, triggers, hooks, api keys), so Claude can set one up in one conversation. Secrets stay out of MCP: connection tokens and credentials are pasted on the dashboard page a result links to. Writing and hosting new tool code is not part of this.
- Read-mostly: reads, plus send_message, reply_to_run, record_outcome, retry/fork, fire_trigger, pause/resume. Tools that stop or remove things (cancel_run, archive_subagent, pause_agent, push_agent_definition) carry `destructiveHint`. No key, gard, worker or Agent create/delete tools.
- Auth: bearer api key (worker keys refused). OAuth for clients that need it (claude.ai) plugs in via `config :norns, NornsWeb.MCP, authenticate:, resource_metadata_url:`, so the cloud can verify its own tokens without core knowing about WorkOS.

### An explicit reply answers only its own question (decided 2026-12-22)
- Reliability guarantee 1 (`reliability.md`). Before, `reply_to_human` found the process by the run's conversation and answered whatever was open there: a late reply to a finished run answered the next run's question, and a retried reply answered the run's next question. A sign-in callback had the same gap across runs.
- The process now checks the run id on every explicit reply and on `credential_connected`, and the question when the caller names one. A refusal logs nothing and leaves the open question open.
- Question identity is `question_id`, `"<step>:<tool_call_id>"` (`Runs.question_id/2`), opaque to clients. The worker's `tool_call_id` alone is not enough: providers that number calls per response give a run's second question its first one's id, and in review a stale id then answered the newer question. A step is one model turn (both step rollbacks, the LLM retry and the cache-miss resend, happen before any response is logged), and ids are unique within a turn. It is derived rather than stored, so a resumed run, which replays the step and re-logs the question, keeps it, and runs parked before it existed have one too. `tool_call_id` is still accepted while it names one question in the run; once reused it fails closed with `question_required`.
- A question is asked only once it is logged. If its `waiting_for_user` event is refused (a model can pass a question that is not text), the run fails with `question_not_recorded` before anything is broadcast; parking on it would leave the log's last question answering for one it never saw.
- Compatibility: a reply may name no question while the run has asked one, so a client that answers one question per run keeps working. Once the run has asked a second, a reply without an id is refused (409 `question_required`): a retry of the first answer is otherwise indistinguishable from a new answer. Read from the run's `waiting_for_user` events, so it holds across a restart. An id that is present must be a non-empty string (422 otherwise; the Registry refuses it too, never reading it as left out); `null` counts as left out.
- Return shapes: the 202 keeps `status` and `run_id` and adds `tool_call_id` and `question_id`; existing 409 bodies are unchanged and the two new ones add `message` and `waiting_for`, which is the question the refusing process held, not a reread. `waiting_for` and the `run.waiting` webhook gain `question_id`. `Registry.reply_to_human` still returns `:ok`; `Registry.answer_question` is the same call returning `{:ok, answered}` with the `waiting_for` keys.
- Unchanged: a plain message into a parked conversation is still the answer, whichever question is open (chat clients don't track question ids), and schedules, event triggers, child notices and launches are still refused as busy. `SubagentProcess.reply_to_human/2` keeps its unchecked form for internal callers holding the process. The run page shows each question's id so a person using the API can name it.

## Open

### Multi-node
- Single-node is the supported deployment. Durability comes from the
  Postgres event log, not from clustering, so one node restarting loses
  no run state. Only the live worker/task view (`WorkerRegistry`,
  `TaskQueue`) is node-local.
- Multi-node is planned, in `plan-multinode.md` (2026-10-16, revised
  2026-12-19 as the high-availability prerequisite for production): a lease row
  per conversation in Postgres decides which node runs a process, the
  task queue and worker connections move to tables, and `dns_cluster`
  connects the nodes for forwarding. Horde was dropped: a CRDT registry
  can hold two processes for one key during a partition and reconcile
  after the duplicate LLM call. Until it lands the hosted instance is held
  at one machine (`fly scale count 1`, boot-time guard in
  `Norns.Application`). `nornscode/norns#17` is the one time this bit, from
  an unclustered multi-machine Fly setup; the 2026-10-16 Fly fleet-wide
  host reboot is why it is now scheduled.

### A content-blind core
- Core already routes on the envelope and stores content without reading it
  (`Norns.Runtime.Content`, the opaque-content suite). What a hosted core
  that *cannot* read content would take, and what still
  touches plaintext (webhook ingress, the dashboard, the def's prompt) is
  in `plan-opaque-core.md` (2026-10-16). Documented, not scheduled: it
  only matters when someone other than the tenant runs core.

### Policy enforcement
- Pre-dispatch hook point in the orchestrator: built 2026-12-16 as `Norns.Subagents.Policy` (allowlist, then caller rules).
- Rule-based (orchestrator evaluates) and LLM-evaluated (worker evaluates) flavors.
- `SubagentPolicy` and `ToolPolicy` are both bespoke policy checks; a third one is the signal to build the generic hook.

### Cloud readiness
Gaps that become real the moment there is a hosted product (see `roadmap.md` § Cloud readiness):
- **API key scoping** — a tenant token is full tenant power. A hosted builder holding one is the same trust problem the worker introspection toolkit was pruned for; scoped keys (read-only, def-write-only) are the pre-cloud form of the capability model. The first scope, a gard worker's key, shipped 2026-10-21 (see § API keys scoped to a gard worker); the builder's scopes are not built.
- **Tenant self-serve** — signup → tenant → key issuance is cloud-repo work, but the core API must not preclude it.
- **Retention** — cron-triggered agents generate events unboundedly; needs a plan before cloud launch, not before growth.
- **Webhook signature verification** — per-hook tokens plus provider signatures (Slack signing secret, Stripe signature) belong in the hooks design from the start.
- **SDK hardening** — the Python serial-task bug and missing graceful shutdown are tolerable for dev workers, not for connectors running 24/7 in managed gards.
