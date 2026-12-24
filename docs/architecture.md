# Architecture

## What Is This

Norns is a durable agent runtime. It orchestrates LLM-powered agents — managing state, checkpointing, retries, and crash recovery — while workers handle all actual execution (LLM calls, tool functions, external API access).

The orchestrator is a pure state machine. It never makes LLM calls or executes tools. You must connect at least one worker for agents to do anything.

## Orchestrator / Worker Split

```
Orchestrator (state machine)              Worker (your code)
  │                                           │
  │  dispatch llm_task ─────────────────────► │  calls LLM API
  │  ◄── llm_response ──────────────────────  │
  │  log event, dispatch tool_task ─────────► │  executes tool
  │  ◄── tool_result ───────────────────────  │
  │  log event, checkpoint                    │
```

Workers connect via `/worker` WebSocket, register their tools and LLM capability, and receive task pushes. Workers hold all API keys and secrets. Norns never sees them.

If a worker disconnects, the tasks it held are re-dispatched, and anything with nowhere to go is queued and flushed when a worker registers.

A worker can also be asleep until it is needed. A **serverless worker** declares its tools and a wake URL up front (`POST /api/v1/serverless_workers`); a task with no connected worker queues as usual and Norns POSTs a signed wake to that URL, the platform starts the worker, and it connects like any other. See `serverless-workers.md`.

The other direction is a **run webhook** (`POST /api/v1/run_webhooks`): a URL Norns POSTs a signed event to when a run parks on a question, completes, or fails, so a client that relays those moments need not poll for them. See `run-webhooks.md`.

## Agent States

Each agent is a GenServer managed by a DynamicSupervisor:

- `:idle` — waiting for a message
- `:running` — driving the LLM loop between dispatches
- `:awaiting_llm` — dispatched LLM task, waiting for response
- `:awaiting_tools` — dispatched tool tasks, waiting for results
- `:waiting_timer` — paused on the `wait` builtin until a timer fires
- `:waiting` — paused on the `ask_human` builtin until a human answers

A message sent while a run is working (not parked) is refused as busy (409),
unless it carries `"interject": true`. Then it is taken into the run under
way: logged as a `user_message` event at once, added to the history just
before the run's next LLM call, or, if the run ends first, sent as the
message of the next run in that conversation. A cancel drops it with the
run. A launch or a cron firing is never taken this way.

That is the `queue` input policy, the default. A subagent can choose another
in `model_config` (`"input_policy"`), or a message can carry one for itself
(`"input_policy"` on `POST .../messages`):

- `steer` — the run under way is superseded: status `superseded`, a
  `run_superseded` event, a `superseded` broadcast and a `run.superseded`
  webhook, and nothing it would have said is delivered. A new run starts with
  every message it left unanswered; its `input.supersedes_run_id` and the old
  run's `superseded_by_run_id` link the two. The response names the new run.
- `interrupt` — superseded the same way, and nothing starts. The message stays
  in the conversation for its next run.

Tool calls out with a worker are not cut off: the message is taken in, and the
run is superseded once their results are back, so a side effect lands in the
history. An LLM call in flight is abandoned at once; when its answer arrives
its usage is logged on the superseded run and the answer goes nowhere (a
cancel and an LLM timeout do the same with their call). If a
supersede fails the message falls back to `queue` (a `supersede_failed` event
says why). Under `steer` and `interrupt` a new run waits `debounce_ms`
(default 1500, max 10000) before its first LLM call, and messages in that
window join it, so a burst becomes one run. Launches and triggers are never
steered or debounced.

A run parked in `:waiting` stays parked indefinitely. There are two ways to
answer it:

- **Just send a message.** `POST /api/v1/agents/:id/messages` to a parked
  agent is treated as the answer. Conversational clients (a Slack bot, a chat
  UI) don't have to track agent state or switch endpoints mid-conversation.
  This is the primary path. A sub-agent launch is never an answer: a message
  carrying lineage to a parked agent is refused as busy (see § "Sub-agent
  conversations"). Neither is a cron trigger: one that fires into a parked
  conversation is refused as busy and that firing is skipped, so the question
  stays open for the human.
- **Answer a specific run.** `POST /api/v2/runs/:id/reply` (`{"answer": "..."}`)
  targets one run explicitly — useful for programmatic clients and for agents
  with several conversations parked at once. The answer is for that run only:
  if the conversation has moved on to a later run, it is refused with 409 and
  nothing is logged. `"question_id"` (from `waiting_for`, the `run.waiting`
  webhook, or the run page) names the question. It is core's, opaque, and
  stable across a restart; the worker's `tool_call_id` is not unique, since
  some providers number calls per response, so it names a question only
  while no other question in the run had it. A reply may name neither only
  while the run has asked one question. Otherwise it is refused with 409
  `question_required`, since a retried answer to the earlier question would
  look the same; naming a question that is not the open one is 409
  `stale_question`. Both carry `message` and `waiting_for`, the question the
  refusing process held, and change nothing. A malformed id (not a
  non-empty string) is 422. The 202 is `{"status": "accepted", "run_id",
  "tool_call_id", "question_id"}`. MCP `reply_to_run` takes the same ids and
  returns the same bodies.

The run's own `status` becomes `"waiting"` while parked, and the run JSON
carries a `waiting_for` object (`question`, `tool_call_id`, `question_id`,
`asked_at`), so polling clients can tell "working" from "waiting on you"
without scraping the event log.

Because the pause is re-derived from the still-pending `ask_human` tool call, a
parked run that crashes re-parks on resume and re-broadcasts its question
rather than resuming the LLM loop.

The agent is never blocked — it always responds to status queries. Agent processes start automatically when a message is sent and stop when idle.

## Agent Modes

**Task mode** (default) — each message starts a fresh run. No history between runs.

**Conversation mode** — messages append to a persistent conversation. The LLM sees full history from previous runs. One agent can handle multiple concurrent conversations, each identified by an external key (e.g., Slack channel ID).

Context management via sliding window (configurable size) prevents unbounded token growth. The window keeps at least `context_window` messages and drops older ones half a window at a time (`Norns.Agents.ContextWindow`), so the front of the list holds still between drops and a provider's prompt cache can read the history back.

## Worker Protocol

Workers join `"worker:lobby"` with their registration:

```json
{
  "worker_id": "my-worker",
  "tools": [{"name": "search", "description": "...", "input_schema": {...}}],
  "capabilities": ["llm", "tools"],
  "features": ["message_cache"]
}
```

`features` are optional protocol extras the worker supports; names a core
does not know are ignored, so a newer SDK joins an older core.

A tool may carry a `pack`, a short lowercase name grouping it with the
worker's other tools (`"pack": "coding"`). It is a label, not a namespace:
calls still route by tool name, and several workers serving one name share
its calls. A subagent's tool policy can allow a whole pack:

```json
{"tools": {"mode": "allowlist", "packs": ["coding"], "allowed_tools": ["send_signal"]}}
```

Packs are resolved each time tools are offered and each time a call is
authorized, so a tool the worker adds to a pack later is allowed without
changing the subagent.

**Who a run acts for.** Every run carries a `caller`, stamped by core when
the run starts from what core itself verified: the API key, the connection
and the sender its gateway reported, the trigger or hook, or the run that
launched it. Never from a field the client filled in (a client's `source`
label stays on `origin`). Kinds are `person`, `agent`, `trigger` and `api`;
an `agent` caller carries `for`, the caller its parent acted for, so a
sub-agent working on a colleague's request still acts for the colleague. A
schedule an agent set for itself is a `trigger` caller with `for` set the
same way, so the owner's reminder may use the owner's tools.
Tool and LLM tasks carry it, and so does the run's JSON. See
`Norns.Runs.Caller`.

```json
{"kind": "person", "id": "slack-acme:U123", "name": "Dana", "via": "channel",
 "connection": "slack-acme", "channel": "general", "shared": true}
```

A subagent's caller rules hide and refuse tools by it. The rule a personal
assistant needs, tools that act as its owner off in shared channels and for
anyone else:

```json
{"tools": {
  "owners": ["person:slack-acme:U123"],
  "caller_rules": [
    {"tools": ["gmail_*", "calendar_*"], "callers": ["owner", "trigger"], "shared": false}
  ]}}
```

`callers` entries are `"owner"`, a kind, or one caller as `"<kind>:<id>"`;
`shared: false` turns the tools off for a request from a shared channel.
Every rule naming a tool must allow it. Like the allowlist, a refused tool
is left out of the offer and a call to it is denied with `tool_call_denied`
(`policy: "caller"`). Both checks run through one pre-dispatch hook,
`Norns.Subagents.Policy`. See `Norns.Subagents.CallerPolicy`.

Task dispatch uses a provider-neutral format. The worker translates to/from whatever LLM provider it uses (Anthropic, OpenAI, etc).

| Direction | Event | Payload |
|-----------|-------|---------|
| Server → Worker | `llm_task` | model, system_prompt, summary, date, messages (or messages_delta), tools, context_policy, caller; `purpose: "compact"` for a summarisation call |
| Worker → Server | `tool_result` | task_id, status, content/tool_calls, finish_reason, usage, model, final_output |
| Server → Worker | `tool_task` | task_id, tool_name, input, run_id, caller, idempotency_key |
| Worker → Server | `tool_result` | task_id, status, result/error |
| Worker → Server | `register_port` | internal_port, name, protocol, url (gard workers only) |
| Worker → Server | `drain` | — : stop dispatching to me; I will finish my in-flight tasks, then leave |
| Server → Worker | `gard_destroyed` | — : the gard this worker claimed is gone; the channel closes |

**History on the wire.** The message list is most of an `llm_task`, and
most of it is what the same worker saw one step earlier. A worker that
joined with `features: ["message_cache"]` keeps the list it was last sent
for each run, and while the same connection serves a run, later tasks carry
`messages_delta: {base_count, drop, append}` in place of `messages`: of
the `base_count` messages held, drop the first `drop`, then append. A
delta against a base the worker no longer holds is answered with
`{"status": "error", "error": "message_cache_miss"}`, and core resends the
whole list at the same step without counting a retry. Dispatch rotates
through a tenant's matching workers, but a run whose last step went to a
worker that still holds its history stays there while that worker
matches, so the delta applies in a fleet too. Compaction tasks always
carry their messages and leave the cache alone. A worker without the
feature gets the full list every step. `Norns.Agents.HistoryDelta` is the
protocol and its reference implementation.

`usage` is `input_tokens` and `output_tokens`, plus `cache_read_tokens` and
`cache_write_tokens` when the provider reports them; both cache counts are
already inside `input_tokens`. `model` is the model that served the call, as
the provider named it. Core keeps both on `llm_response` and
`context_compacted` (falling back to the def's model) so each call can be
priced from its own event. `Norns.Runs.Cost` does that when a run is read
(`cost` on the run JSON and the run page; `total_cost` adds every sub-agent
run below it): tokens are stored, dollars are
not, so a price change never rewrites history. The table holds Anthropic
first-party rates; operators add other models in config, and a model with
no price is reported as unpriced rather than free.

**Content is opaque to the orchestrator** (`Norns.Runtime.Content`,
`decision-log.md` § Content is opaque). Core routes on the envelope — roles,
kinds, tool names, ids, steps, usage — and never reads or writes the text
the model sees. Consequences on the wire: the def's `system_prompt` goes out
verbatim and the worker composes the prompt (appending `summary` and
`date`); the worker reports `final_output` because deciding what the run
said needs to read text; tool results older than the last two turns are
elided by the LLM worker, not by core; and every result core resolves
itself carries a `kind` plus envelope `data` (`timer_completed`,
`tool_denied`, `subagent_completed`, `list_agents`, …) that the worker
renders to prose. `Norns.TestWorker.Format.render_message/1` is the reference
rendering. Any content position — message text, tool arguments, tool
results, questions, output — may hold a string, a map, or an opaque block
`{"$enc": "v1", ...}` that only a worker holding a key can read.

A worker shutting down cleanly sends `drain`, finishes and reports the
tasks it already holds, then leaves. New work that would have reached it
queues (or goes to another matching worker) until a replacement registers.
A worker that just disconnects has the tool calls it was holding
re-dispatched — the same call, with the same task id and the same
idempotency key, to whatever worker can take it, or to the queue until one
registers. Three attempts in total: a task that outlives three workers is
more likely to be why they died than a victim of it, and after that the
agent is told and can decide.

Handing the agent a failed tool result instead is the version that looks
safer and is not. The model reads "worker disconnected", retries, and that
retry is a *new* call at a new step with a new idempotency key, which no
worker can recognise — so the side effect happens again.

Norns runs as a single node. That is the supported deployment, and the
durability story does not depend on it: run state lives in Postgres and is
rebuilt from the event log, so a restart of that one node loses nothing.
What is node-local is the *live* view of connected workers.
`GET /api/v1/workers` (`NornsWeb.WorkerController`) answers from
`Norns.Workers.WorkerRegistry`, a plain GenServer holding the WebSocket
connections that registered with this node; `Norns.Workers.TaskQueue` has
the same shape. Neither is clustered — there is no libcluster or Horde in
`mix.exs` — so two nodes would run independent, unsynchronised copies of
both, and a worker registered on one would be invisible to dispatch on
the other (that failure was observed once on Fly, `nornscode/norns#17`).
Multi-node deployment is planned: libcluster for node discovery and a
port of both registries to Horde (`docs/roadmap.md` § "Multi-node / Horde
clustering", `docs/decision-log.md` § "## Open" > "Multi-node"). Pull
requests toward it are welcome. Until it lands the deployed app is held at
one machine (`fly scale count 1`, see `fly.example.toml`) and the boot-time guard
in `Norns.Application` warns if a second connected node ever appears.

## Runtime Contracts

### Events

All state is captured as versioned, validated events (`schema_version: 1`). Events are constructed via `Norns.Runtime.Events` which validates payloads before persistence.

- **Lifecycle:** `run_started`, `run_completed`, `run_failed`
- **LLM:** `llm_request`, `llm_response`
- **Tools:** `tool_call`, `tool_result`, `tool_duplicate`
- **Checkpointing:** `checkpoint_saved`, `context_compacted`
- **Human-in-the-loop:** `waiting_for_user`, `user_response`
- **Sub-agents:** `subagent_launched`, `subagent_launch_allowed`, `subagent_launch_denied`, `subagent_list_allowed`, `subagent_list_denied`, `subagent_inspect_denied`
- **Retry:** `retry`

`llm_request` records `tools`: the names of every tool offered to the model on
that step. It's what makes it possible to tell after the fact that a model
called something it was never given, or was given tools and ignored them.
Names only — full schemas would bloat every row for no analytical gain. The
field is optional, so events written before it existed still validate.

`llm_request` carries `messages` only on a run's first request: that is the
history the run started from, and replay and fork read it back from there.
Later requests record `message_count`; what they add is already in the log
as `llm_response` and `tool_result`. `checkpoint_saved` is likewise a
marker — step, `message_count`, and the compaction summary — since the
history at that point is the opening history plus the events before it.
Both used to copy the whole list, which made a run's storage grow with the
square of its length (2026-10-16). Logs written before still replay: a
checkpoint that carries `messages` is honoured as a snapshot.

### Sub-agent authorization

`launch_agent` and `list_agents` are authorized server-side, in the built-in
tool path — not by prompting. Policy lives in the agent's `model_config`:

```json
{
  "subagents": {
    "mode": "allowlist",
    "allowed_agents": ["hello-bot"],
    "allow_list_agents": false,
    "max_depth": 3
  }
}
```

| Mode | `launch_agent` |
|------|----------------|
| `open` (default) | any agent in the same tenant |
| `allowlist` | only agents named in `allowed_agents` |
| `disabled` | denied |

`allow_list_agents` (default `true`) controls `list_agents`. Agent lookup is
tenant-scoped, so a cross-tenant target is never launchable regardless of mode.

Every decision — allowed or denied — is recorded as an event carrying
`requesting_agent_id`, `requesting_agent_name`, `mode`, the `target_agent_name`
where applicable, and a `reason` code on denials (`disabled`,
`not_allowlisted`, `list_agents_disabled`, `max_depth`). Denials also return an
error tool result, so the model learns it was refused rather than silently
losing the call.

Defaults are permissive, so agents without a `subagents` block behave exactly as
before.

### Tool catalog

`GET /api/v1/tools` returns the tools an agent in this tenant can currently
call. It answers the question you have to settle before writing an agent
definition: will the tools I name actually be there?

The list comes from `Norns.Tools.Catalog`, which is also what the `/tools`
dashboard reads. The composition — built-ins, then locally registered tools,
then tools advertised by connected workers, deduplicated by name — used to be
repeated at each call site, which let a page describe a surface that didn't
match what agents were given. A worker cannot shadow a built-in, because
dispatch resolves built-ins first.

Each entry carries `source` (`builtin`, `local`, `worker`), `input_schema`,
`side_effect` and `pack` (null when the worker gave none). Worker tools exist only while their worker is connected, so
`meta` reports what's there to serve them:

```json
{
  "meta": {
    "workers_connected": 1,
    "workers": [{"worker_id": "docs-worker", "capabilities": ["tools"], "tool_count": 2}],
    "llm_available": true
  }
}
```

Without that, an empty tool list is ambiguous — nothing registered, or nothing
connected, are different problems. Note that `llm_available` has wider scope
than `workers_connected`: LLM dispatch falls back to `:default`-tenant workers
that serve every tenant, while tool dispatch does not. The two disagreeing is
expected.

### Trace summaries

`GET /api/v1/runs/:id/summary` returns a fixed-size account of what a run did:
verdict, counters, per-tool usage, a collapsed timeline, and detected signals.

It exists because the event log doesn't scale as a *reading* surface. A
200-step run holds hundreds of events with full tool results in them, so
anything trying to reason about a run either drowns or has to page through
it. The summary stays a few kilobytes
regardless: consecutive steps calling the same tool with the same result class
collapse into one entry carrying a count and a sequence range, and the middle
of a long timeline elides to a single marker. Nothing is discarded; every
elision carries the range needed to fetch the detail from `/events`.

Measured on synthetic runs: 200 steps produced 6.4 MB of event payloads and a
5.4 KB summary, barely larger than the 50-step case.

Signals are observations, not advice — `loop`, `max_steps`, `tool_failing`,
`unknown_tool`, `no_tool_use`, `parked_unanswered`, `retry_storm`,
`unreturned_call`. Each carries a severity and the sequence range that
evidences it. They deliberately don't suggest fixes.

`unknown_tool` and `no_tool_use` depend on `llm_request` recording the names of
the tools offered to the model. Runs predating that field report neither rather
than guessing.

Message content, system prompts, and full tool results are never included.
Results are truncated; arguments are inspected so a string is distinguishable
from a number.

### Run lineage and nesting depth

Every run records `parent_run_id` and `depth`. A user-initiated run is a root:
`parent_run_id` is `nil` and `depth` is `0`. A run launched via `launch_agent`
points at its parent and sits one level deeper.

`max_depth` (default `3`) bounds nesting, counted absolutely from the root.
It exists to stop runaway recursion — agent A launching B launching A. It is
deliberately *not* a cost control: one agent launching fifty children at depth 1
costs far more than a chain of five, and depth says nothing about that. Bound
fan-out separately if you need a spend ceiling.

The check runs before the child is spawned, so a denied launch creates no run.
Previously nesting was unbounded, so the default only affects agents that were
already recursing more than three levels deep.

The `launch_agent` tool result is a JSON object rather than the child's bare
output:

```json
{"run_id": 482, "status": "completed", "output": "..."}
```

The `run_id` lets a parent inspect *how* a sub-agent reached its answer through
the run's event log, not just what it said.

### Recovering a parent that was awaiting a sub-agent

A pending `launch_agent` is re-dispatched on resume like any other tool call,
but it must not re-run: the child is the expensive half of a delegation, and
the parent's event log already names the run it started.

So `subagent_launched` tags the pending call with its `child_run_id`, and
resume reattaches instead of relaunching. If the child is already `completed`
or `failed`, its result is synthesized from the run row. If it's still in
flight, the parent subscribes and waits — and resumes the child itself if no
process is behind it, since a partial crash can leave the parent recovered and
the child not.

The parent subscribes before reading the child's status, so a child that
finishes in that window is caught by the broadcast rather than missed. Both
paths firing is fine: the first resolution clears the pending call and the
second is dropped.

Pending sub-agents are tracked by child *run* id. One step can launch the same
agent twice, and the completion broadcast is per-agent, so the run id is the
only thing that tells the two results apart.

If the child run is gone entirely, the call returns an error. Relaunching would
look like recovery while quietly paying for the work a second time.

### Sub-agent conversations

By default every `launch_agent` call starts the child in a fresh conversation:
it remembers nothing between assignments, and any number of copies can run at
once. A child can opt into one conversation per parent conversation instead,
in its own `model_config`:

```json
{"subagent_conversation": "per_parent"}
```

| Value | Child conversation key |
|-------|------------------------|
| `per_launch` (default) | `subagent_<tool call id>_<unique>` |
| `per_parent` | `subagent:<parent conversation id>` |

The setting belongs to the child because it describes the child: a coder
editing a working tree wants one memory and one writer at a time; an explorer
wants neither. Keys are already scoped by the child agent (the registry and
the conversation's unique index are both per agent), and every child key
starts with `subagent`, which is how a client tells a child conversation from
a session. A parent run with no conversation falls back to `per_launch`.

A conversation is one process, so a `per_parent` child that is still working
refuses the next launch. The parent gets an error result with
`kind: "subagent_busy"` and `data: {"agent_name": ...}`, and no child run is
created. That includes a child parked on `ask_human`: a message to a parked
agent is normally taken as the answer, but a launch is refused instead, so a
parent's instructions can never be read as the user's reply to the child's
question.

Recovery is unchanged. A resumed parent restarts an orphaned child under the
key its run's conversation records, so a `per_parent` child comes back where
the next launch from that session will look for it, with its history.

### Error Classification

| Class | Example | Retry behavior |
|-------|---------|---------------|
| `transient` | timeout | up to 3 retries, exponential backoff |
| `external_dependency` | rate limit, upstream down | up to 10 retries, linear backoff |
| `validation` | invalid payload | terminal |
| `policy` | policy violation, cancelled | terminal |
| `internal` | unexpected error | terminal |

### Fork

`POST /api/v1/runs/:id/fork` with `{step, message?, system_prompt?, model?}`
starts a new run from the parent's history as it stood after `step`
(`Norns.Runs.Fork`). The history is replayed from the log the way resume
replays it, starting from what the run's first `llm_request` carried (a
conversation's row has moved on since) and folding the events up to the
step, so any step is forkable whatever the checkpoint policy. A step that
ended with unanswered tool calls loses
that assistant turn. The messages and the compaction summary become the
fork's first `checkpoint_saved`, and the process resumes from it like any
other run. A fork is a task-mode run (`trigger_type: "fork"`,
`input.fork = {run_id, step}`) in a fresh conversation, on the parent's
gard. `system_prompt` or `model` overrides create a variant agent (the def
with the overrides applied, named `<agent>-fork-<n>`) and fork onto it,
since the process re-reads its def every step and the override has nowhere
else to live. The run page has a "fork from step" button on every LLM
response; `nornsctl runs fork <id> --step N` does the same.

### Compaction

A `context_policy` on the def (`{"compact_at": tokens, "keep": messages}`,
in `model_config`) folds the older history into a running summary once an
LLM response reports `compact_at` input tokens. Core takes the messages
before the last `keep` (backed up to a tool-call pair boundary), sends them
to the LLM worker as an `llm_task` with `purpose: "compact"` and the
current summary, and the worker writes the prose: it returns the new
summary as content. Core appends `context_compacted`, writes a checkpoint
whatever the checkpoint policy, replaces its message base with the kept
tail, and continues. The summary rides in every later `llm_task` envelope
as `summary`, is stored on the conversation, and is restored on replay from
the checkpoint or the event. Core never reads it, so the same path works
on encrypted content. The compaction call's tokens count toward the run.
Workers skip their own tool-result elision when `context_policy` is in the
envelope. A worker that does not know `purpose` answers the folded history
like a normal turn, so compaction needs Python SDK ≥ 0.6 or Elixir SDK ≥ 0.3.
Use `context_strategy: "none"` with it; a sliding window would trim the
kept tail again.

### Idempotency

Tools a worker declares `side_effect: true` get a deterministic key — `run:<id>:step:<n>:tool:<call_id>:name:<tool>[:gard:<id>]` — built from things that survive a crash, so the same call re-dispatched after one carries the same key it carried the first time.

Core cannot know whether the effect landed: the reason it re-dispatches is that the result never reached it. The worker can, and the key is how it is asked. A worker that has already completed that call answers from the result it kept and flags it; core appends a `tool_duplicate` event (pointing at the earlier result when one is in the log) and the run continues with the result the model was waiting for.

The worker's record of what it has completed is kept on disk (Python SDK: `NORNS_STATE_DIR`, else a file under the system temp dir), because the case the key exists for is the worker dying — one that came back with an empty head would do the effect a second time.

What this does not close, and cannot: the record is written after the tool handler returns, so a worker killed *between* the effect landing and that write remembers nothing, and the re-dispatched call runs it again. Recording before executing only moves the hole — then a worker that dies mid-call has claimed something that may never have happened. This is the dual-write problem and it has no local solution. The guarantee is at-least-once with a strong duplicate suppressor, and where "twice" is genuinely unacceptable the key has to reach something that dedupes on it — which for most payment and messaging APIs means their own idempotency header.

### Checkpoint / Restore

- `checkpoint_saved` marks a durable point: step, message count, and the compaction summary if there is one
- `context_compacted` records a compaction: how many leading messages were folded, how many kept, and the summary as content. Replay drops the prefix and carries the summary
- Replay starts from the run's opening history (its first `llm_request`) and folds the events in order. A checkpoint that carries `messages` — a fork's opening one, or one written before checkpoints became markers — is used as the starting point instead
- Pending tool calls with no result trigger re-dispatch on resume
- Proven by the replay conformance test suite

### Failure Inspector

Failed runs expose `error_class`, `error_code`, `retry_decision`, last checkpoint, and last event — enough to diagnose failures in under 60 seconds.

## Data Model

```
tenants        — name, slug, api_keys
agents         — name, purpose, system_prompt, model, model_config, max_steps, status
conversations  — agent_id, key, messages (jsonb), summary, message_count
runs           — status, trigger_type, input, output, failure_metadata, agent_id, conversation_id
run_events     — sequence, event_type, payload (schema_version: 1), source, metadata, run_id
```

## REST API

```
POST   /api/v1/agents                         — create agent
GET    /api/v1/agents                         — list agents
GET    /api/v1/agents/:id                     — show agent
POST   /api/v1/agents/:id/messages           — send message (returns run_id)
GET    /api/v1/agents/:id/runs               — list runs
GET    /api/v1/agents/:id/conversations      — list conversations
GET    /api/v1/runs/:id                      — run details + failure inspector
GET    /api/v1/runs/:id/events               — event log
GET    /api/v1/runs/:id/summary              — fixed-size trace summary
POST   /api/v1/runs/:id/fork                 — new run from the history after `step`; optional message, system_prompt, model
GET    /api/v1/sessions                      — every conversation across agents and gards with its latest run and live state (`?limit=`, `?archived=true`, `?subagents=false` for top-level only)
GET    /api/v1/sessions/:id                  — one session with its messages
GET    /api/v1/tools                         — tools callable in this tenant
```

Auth via `Authorization: Bearer <token>`. Real-time events via WebSocket at `/socket`.

## Supervision Tree

```
Norns.Supervisor
├── Repo (PostgreSQL)
├── PubSub
├── DynamicSupervisor
│   └── Agent processes (state machines)
├── WorkerRegistry (tracks connected workers)
├── TaskQueue (holds tasks for disconnected workers)
└── Phoenix Endpoint (REST, WebSocket, LiveView)
```

## Dashboard

LiveView UI at `/`:
- Agent list with live status
- Agent detail with config editing, message input, live event stream
- Run detail with event timeline, failure inspector, retry/cancel buttons
- Tools view showing worker-provided tools
- Workers view: every worker connected to this node, with capabilities, tools, gard, and whether it is draining; declared serverless workers that are asleep are listed below with their last wake
- Tenant setup on first visit
