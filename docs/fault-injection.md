# Fault injection

A repeatable fault-injection suite for the runtime reliability contract
(`docs/reliability.md` in the review thread; seven guarantees, baseline
`ca78c86`, rebased onto `e18bd2d`). It covers four fault families first:
process death, terminal replay, worker reconnect last, and duplicate
replies. It ends with the standalone rehearsal harness: a smoke run done,
and the 72-hour run described but not started.

Two kinds of test, kept apart:

- **CI scenarios** (`test/fault_injection/*_test.exs`, untagged) hold on
  the baseline and run in the normal suite.
- **Baseline probes** (`test/fault_injection/baseline_probes_test.exs`,
  one `@tag :fault_probe` per open probe) assert what the contract
  requires. All failed on the baseline; P4.\* and P5.1 are fixed on
  `0aa2814` and now run in CI. `test/test_helper.exs` excludes the tag by default.
  See "Promoting a fixed probe" below.

No implementation code was changed.

## How it works

Everything goes through public interfaces. Runs start with
`POST /api/v2/subagents/:id/messages`. Replies go to
`POST /api/v2/runs/:id/reply` and cancels to `POST /api/v2/runs/:id/cancel`.
Work is served by disposable workers that authenticate on
`NornsWeb.WorkerSocket` with an API key, join `worker:lobby`, and answer
`llm_task` and `tool_task` with `tool_result`. Payloads are round-tripped
through JSON, so the worker sees what a remote worker would see.

| Module (test/support/fault_injection/) | Role |
|---|---|
| `ChannelWorker` | Disposable worker. Tool plans `:ack`, `:hold`, `:effect_then_hold` (acts, never acknowledges). `dedupe: true` treats the ledger as its durable memory and answers a known key with `duplicate: true`. |
| `Ledger` | External record of model requests, deliveries, effects and duplicates. An ETS table owned by a process linked to nothing in Norns, so it outlives every process a test kills. |
| `Script` | The model's steps, shared by every incarnation of a worker. A step can be `:hold`, which takes the call and never answers. |
| `Norns.FaultInjection` | Faults and observation (below). Detaches the shared `:default` test worker for each scenario, so no task can quietly fall back to it, and restores it on exit. |
| `Terminal` | Runs that completed, failed or were cancelled, and the snapshot recovery must not change. |

The faults:

- `kill_subagent/2`: one subagent process is suspended, then killed
  (`:kill`, no terminate callback). The node stays up.
- `kill_worker/2`: the worker's channel supervisor and process are killed.
  The socket drops with no drain.
- `restart_core/1`: what a node restart does to memory. Every subagent
  process and worker connection is killed, and `WorkerRegistry` and
  `TaskQueue` are terminated and restarted empty. This is a manual restart,
  so it does not count against the supervisor's restart limit. It is
  followed by `resume/1`, the boot-time `ResumeSubagents.resume_orphans/0`,
  timed.

A real BEAM restart is covered by the rehearsal smoke run (below).

## Running

All mix commands run in Docker Compose under their own project, with
throwaway credentials and no published ports:

```bash
# once: a worktree-local .env (gitignored) with throwaway credentials
cp .env.example .env   # then set POSTGRES_PASSWORD and DATABASE_URL to a random local value

cat > /tmp/norns-fi.override.yml <<'EOF'
services:
  db:
    ports: !reset []
  app:
    ports: !reset []
EOF
dc() { docker compose -p norns-fault-injection -f docker-compose.yml -f /tmp/norns-fi.override.yml "$@"; }

# CI scenarios (also part of the full suite)
dc run --rm -T -e MIX_ENV=test -e POSTGRES_HOST=db app mix test test/fault_injection

# baseline probes: expected to fail until the defects are fixed
dc run --rm -T -e MIX_ENV=test -e POSTGRES_HOST=db app mix test test/fault_injection --only fault_probe

# repeat with fixed seeds
for s in 1 2 3 4 5 6 7 8 9 10; do dc run --rm -T -e MIX_ENV=test -e POSTGRES_HOST=db app mix test test/fault_injection --seed $s; done

# tear down the disposable stack and its volumes
dc down -v
```

Scenarios that time recovery print a line such as
`[fault-injection] scenario=wait-deadline-core-restart recovery_ms=1 wait_elapsed_ms=3227`.

## Recorded results

First recorded on `ca78c86` (2026-12-22), and again on `e18bd2d`
(2026-12-23) after rebasing. Image: `hexpm/elixir:1.18.5` with OTP
27.3.4.19 and `postgres:16-alpine`.

- CI scenarios: 18 tests, 0 failures, with each of seeds 1–13 on
  `ca78c86`. On `e18bd2d`, with the no-ID retry test added: 19 tests,
  0 failures.
- Probes: the first ten failed with each of seeds 0–3 and 11 on
  `ca78c86`, with the same observed values every time. On `e18bd2d`, P1.4
  makes 11, and all 11 fail.
- Full suite at seed 4242: 1151 tests, 0 failures, 10 excluded (the
  probes). The existing suite on its own gives 1123 tests and 0 failures.
  Three Ecto sandbox "shared mode" warnings appear in both runs; they come
  from existing tests, not these.

### Integration check (2026-12-24)

Revisions:

- Harness branch `fault-injection` at `6dd4d62`. That is `49d11fa` with
  `origin/main` `0aa2814` merged in, no conflicts.
- A throwaway copy at `1537a66`: `0aa2814`, then `6b38a28` (#203,
  approval integrity), `8f9d984` (#206, tenant isolation) and `6dd4d62`
  merged in that order. All merged cleanly with no hand resolution. The
  copy was a detached scratch worktree, and none of it is on the harness
  branch.

| | `0aa2814` + harness | + #203 + #206 |
|---|---|---|
| CI scenarios (19) | pass | pass |
| P4.completed, P4.failed, P4.cancelled | **pass** | pass |
| P5.1 | **pass** | pass |
| P1.1, P1.2, P1.3, P1.4 | fail | **pass** |
| P3.1, P3.2, P2.1 | fail | fail, at the same assertions as the baseline |
| Full suite, seed 4242 | 1192 tests, 0 failures, 7 excluded (after promotion) | 1250 tests, 0 failures, 11 excluded (before promotion) |

The integration copy gave the same probe results with seeds 0–4.

Probes that now pass do so for the contract's reasons, not by accident:

- **P1.\*.** #203 refuses a reply for a run that is not the one parked
  (409 `run is not waiting for input`). A named question that is no
  longer open gets 409 `stale_question`. A reply that names no question,
  once the run has asked more than one, gets 409 `question_required`.
  That last one is the decision on P1.4's ambiguity, and it satisfies the
  probe's 4xx.
- **P4.\* and P5.1.** These were fixed on main by #207 and the
  terminal-write work before it (`docs/terminal-writes.md`): a run's end
  is one write, and a resumed call keeps its recorded key.

Promotion:

- P4.completed, P4.failed, P4.cancelled and P5.1 have their tags removed
  on this branch. They pass on `0aa2814` with seeds 1–5.
- P1.1–P1.4 are eligible once #203 is on main. When promoting P1.4,
  consider pinning it to 409 `question_required`, the behaviour #203
  chose.
- P3.3, added later on review (a resumed wait woken early), fails on
  `0aa2814` and stays tagged.
- P3.1, P3.2 and P2.1 stay tagged. Neither PR addresses process death with
  the node up (`restart: :temporary`, resume only at boot), and #206
  covers § 6, for which this suite has no probe.

### After review of `a319e9a` (2026-12-24, on `0aa2814`)

This round added the P3.3 probe, the rehearsal kill tests, and the
deadline wait's lower bound. No live, smoke or 72-hour run.

- Fault-injection CI: 34 tests, 0 failures, 8 excluded, with each of
  seeds 1–5. The pinned wait woke at 3.21–3.22 s every time.
- Probes: 8 fail with each of seeds 0–2 (P3.1, P3.2, P3.3, P2.1,
  P1.1–P1.4). P1.\* pass once #203 is merged (above).
- Full suite, seed 4242: 1204 tests, 0 failures, 8 excluded.
- `harness_check.exs` 8 of 8 and `test_rehearsal.py` 32 of 32 passed
  (9 and 44 after the re-review fixes; see Offline tests);
  `mix format --check-formatted` is clean.

After the re-review of `aca8699`: fault-injection CI 35 tests, 0
failures, 8 excluded, with each of seeds 1–3, and the probes unchanged
(8 fail). The full suite at seed 4242 ran to Mix's own end, exiting 0
with one seed line: 1197 tests, 0 failures, 8 excluded, the late-loaded
files included. `harness_check.exs` 9 of 9 and `test_rehearsal.py` 44 of
44 pass, and formatting is clean.

### CI scenarios (pass)

| § | Scenario | Checked |
|---|---|---|
| 3 | A parked `ask_human` survives a core restart | Reply accepted after recovery. Exactly 2 model requests, 1 answer for the question, 1 `run_completed`. Recovery: 1–2 ms to restart the processes; the question was answerable 3 ms after recovery began. |
| 3 | A `wait` of 3 s, paused early in a wall-clock second, core restarted 1.2 s in | Wakes 3.22–3.24 s after the pause (measured between its own events), inside [2.95 s, 4.1 s). Remaining time is counted in whole seconds, so up to 1 s late is by design. Pausing late in a second instead makes it wake early: P3.3. |
| 3 | A pending `launch_agent` child parked on its own question; parent and core restart | The parent adopts the same child run (only one child run exists). The launch's `tool_result` names that run. 4 model requests in all. |
| 4 | Completed, failed and cancelled runs, each through two rounds of restart and recovery | Row status, event log, model requests, conversation runs and messages unchanged. No process resumed. |
| 4 | A completed run's row, log and conversation agree | One `run_completed`, last conversation message = output. |
| 5 | Worker acts, dies before ack; core stays up | Re-dispatched with the recorded key, `run_id` and `subagent_id`. A deduplicating worker acts once and `tool_duplicate` is logged. |
| 5 | Same, with a core restart and the worker back *before* recovery | Same key, one effect. |
| 5 | Same, with a worker that ignores keys | Two effects under the same key: the contract's own caveat, recorded as behaviour. |
| 5 | LLM worker dies mid-call under `retry_last_step` | A `retry` is logged, and the run completes when a worker returns (2 model requests). |
| 5 | LLM worker dies mid-call under the default `stop` policy | Run fails with `worker_disconnected`; one `run_failed`. |
| 1 | Two concurrent replies to one question | Exactly one 202 and one 409, one `tool_result`, 2 model requests. |
| 1 | A repeated reply after the run finished | 409, event log unchanged. |
| 1 | A reply after a core restart | Accepted once, then 409; one answer. |
| 1 | `schedule`, `event` and `child` messages into a parked conversation | `:busy`. The question stays open, no answer logged. |
| 1 | An ordinary message into a parked conversation | Taken as the answer to the same run (the documented input policy). |
| 1 | An identical no-ID reply retried while the run works on the first answer (no question open) | 409. One answer, run still `running`. |

### Baseline probes (as first recorded)

| ID | § | Scenario | Contract | Observed on `ca78c86` |
|---|---|---|---|---|
| P3.1 | 3 | Parked run; its subagent process is killed and the node stays up | Question stays answerable | `POST /runs/:id/reply` returns `409 {"error":"agent is not running"}` for the whole 3 s window, and for as long as the node stays up |
| P3.2 | 3 | Subagent killed while a tool call is out; the worker, which acted and held its answer, then delivers it, and answers a re-sent call under the same key as a duplicate | Run reaches a terminal status, with one effect | Run stays `running` 5 s later. Log ends `run_started, llm_request, llm_response, tool_call` |
| P3.3 | 3 | A 3 s `wait` paused about 0.45 s into a second; core restarted just after the second after next begins (1.4–1.6 s in) | Wakes no earlier than its deadline | Wakes 2.58–2.60 s after the pause, on `0aa2814` (added 2026-12-24; the same code is in `ca78c86`) |
| P2.1 | 2 | Parked process killed, then a person sends a message to the conversation | At most one active run; the message answers the question | Two active runs in one conversation (`waiting` and `running`). The message started a new run instead |
| P4.completed | 4 | `run_completed` logged, row left `running`; two recoveries | Row reconciled, no new work | New `llm_request, llm_response, run_completed`. Model requests 1 → 2, terminal events 1 → 2 |
| P4.failed | 4 | `run_failed` logged, row left `running` | Stays failed | Re-run, and the row ends **`completed`**. Model requests 1 → 2, terminal events 1 → 2 |
| P4.cancelled | 4 | Cancelled while parked (`run_failed`, code `cancelled`), row left `waiting` | Stays cancelled | Re-run, and the row ends **`completed`**. Model requests 1 → 2 |
| P5.1 | 5 | Worker acts and dies; core restarts; recovery runs before any worker reconnects | Retry carries the recorded key; one effect | Recorded key `run:33:step:1:tool:call_fx:name:send_email`. Deliveries carried `[that key, nil]`, so there were 2 effects, even with a deduplicating worker |
| P1.1 | 1 | Run A asked and was answered; run B (same conversation) asks; reply sent to A | 409, B untouched | 202. B's question took A's answer and B completed |
| P1.2 | 1 | As P1.1, with a core restart before the stale reply | 409 | 202; B's question answered once by the stale reply |
| P1.3 | 1 | One run asks two questions; a retried reply naming the first (`tool_call_id: "ask_1"`) arrives while the second is open | 409 | 202; the second question was answered by the retry |
| P1.4 | 1 | The same, but the retry is identical and names no question (the client lost the first 202) | 4xx, second question untouched | 202; `ask_2` answered once by the retry |

P1.4 is the ambiguous case. With no question named, the server cannot
tell a retry from a real answer to the next question. The probe asserts
the strict reading: an explicit reply that names no question is not
applied to a question other than the one open when it was sent. A fix
might instead require a question id (422 without one) or honour a client
idempotency key. Whichever it chooses, change this probe as a recorded
decision, not just to make it pass. The early-retry case, where no
question is open yet, already holds and is in CI.

### Suspected causes (read, not yet confirmed by a fix)

- **P3.1, P3.2, P2.1.** Subagent processes are `restart: :temporary`
  (`lib/norns/subagents/process.ex:7`), and orphaned runs are resumed only
  at boot (`lib/norns/application.ex:37`). While the node stays up, nothing
  restarts a dead process. The reply looks up the process
  (`lib/norns/subagents/registry.ex:76`), a worker's result goes to a dead
  pid, and a new message starts a fresh process that knows nothing of the
  parked run.
- **P4.\*.** `Replay.rebuild_state/2` never reads `run_completed` or
  `run_failed`. It sets the status to `:running`
  (`lib/norns/subagents/replay.ex:52`), and the resume action falls back to
  `:llm_loop` (`replay.ex:179`). `ResumeSubagents` selects by row status
  alone (`lib/norns/workers/resume_subagents.ex:46`). The event is written
  before the row (`process.ex:3011`), so a crash between the two leaves
  exactly this state.
- **P5.1.** Whether a call gets a key is decided from the tools currently
  on offer (`process.ex:653–658`, `idempotency_keys/3` at `process.ex:510`).
  A worker tool counts as side-effecting only while a worker serving it is
  connected. On resume the pending calls are re-dispatched without being
  logged again (`process.ex:479`), and the key already recorded on the
  `tool_call` event is not read back.
- **P3.3.** `wait_remaining/2` (`lib/norns/subagents/process.ex:3601`)
  takes `DateTime.diff(now, started_at, :second)`, and Elixir rounds
  each timestamp down to its whole second before subtracting:
  `DateTime.diff(~U[…07.100000Z], ~U[…05.900000Z], :second)` is 2, though
  1.2 s passed. A resumed wait sleeps `seconds - 2` and wakes up to a
  second early. Whether it does depends on where in the wall-clock second
  the pause fell, not on the test seed. The CI wait test used to have only
  an upper bound, which is why it passed: about one run in five would
  have woken early unseen. It now pins the pause early in a second and
  asserts both bounds; P3.3 pins the case that fails.
- **P1.\*.** `POST /runs/:id/reply` uses the run only to find the
  conversation's process (`lib/norns_web/controllers/run_controller.ex:100`,
  `registry.ex:76`). The process accepts the reply for whatever question is
  open (`process.ex:305`). Neither checks that the run is the one parked,
  nor which question is meant. The run JSON already exposes
  `waiting_for.tool_call_id`, so a client can name the question; P1.3
  sends it as `tool_call_id`, the likeliest shape for a fix.

### Promoting a fixed probe

When a fix lands on main:

1. Rebase this branch onto it and run
   `mix test test/fault_injection --only fault_probe --trace`. A probe
   listed without a failure number now passes.
2. For each one, delete that test's `@tag :fault_probe` line. It then runs
   in the default suite and in CI. Leave it in `baseline_probes_test.exs`,
   so its ID still matches this document, or move it into the CI file for
   its guarantee.
3. Run the CI scenarios across several seeds
   (`for s in 1 2 3 4 5; do ... --seed $s; done`) to check that the
   promoted test is stable, then the full suite.
4. In the probe table here, move the row to "CI scenarios", noting the
   fixing commit.
5. A probe that a fix changes *on purpose* (P1.4 especially): rewrite it
   to the behaviour chosen, and say why in the commit.

A probe that still fails stays tagged. Never loosen a probe's assertion
to get it to pass.

### Not tested here

The contract asks for untested scenarios to be named. This suite does not
cover:

- § 2, two senders racing the recovery of a parked run. P2.1 covers a
  single sender after a kill.
- § 6, account and Agent boundaries.
- § 7, accounting and the 10,000-conversation process and memory
  measurement.
- A real BEAM or container restart in CI. The rehearsal smoke run covers
  one, outside CI.
- Database outages. Every scenario assumes storage is up.
- Gard-bound runs, serverless (wake-on-demand) workers, code mode, worker
  drain during faults, and multi-node.
- `ask_agent` children, and a child that is still running (not parked)
  when the parent dies.

Checked and ruled out along the way: after a subagent is killed with a
call out, a worker reconnect does not re-deliver the dead run's call (one
delivery, one effect).

## Local rehearsal

A standalone harness in `test/rehearsal/`. It runs a real core (a named
BEAM node in its own container) against an external scripted worker. The
ledger is kept outside Norns. Faults are real container kills. The smoke
run below exercised it. The 72-hour run has not been started.

| File | Role |
|---|---|
| `compose.rehearsal.yml` | Overlay on `docker-compose.yml`. Core runs `MIX_ENV=prod mix phx.server` as node `norns` with a random cookie, on a fresh `norns_rehearsal` database. The worker and harness run on `elixir:1.18-alpine`. `ports: !reset []` everywhere, so nothing is published. |
| `lib.exs` | Shared stdlib-only code: an fsynced JSON-lines ledger, an RFC 6455 WebSocket client, the Phoenix V2 channel framing, and HTTP over `:httpc`. |
| `worker.exs` | The worker. It speaks the public protocol on `/worker/websocket`, joins `worker:lobby` for the Agents in `WORKER_AGENTS` (default `steward`), and reconnects with backoff. A deterministic model works from the last user message (`effect W`, `approve W`, `delegate W`, `wait W S`, `slow W S`, `heartbeat`). Three harmless tools (`ledger_effect`, `heartbeat`, `slow_effect`) each write to the ledger, fsynced, before acknowledging. With `DEDUPE=true` it keeps seen keys in `$STATE` and answers a repeat with `duplicate: true`. |
| `steward.json` | The steward Agent: a lead `steward` and a `steward-helper` for delegation. The harness pushes it with `PUT /api/v2/agents/steward`. |
| `harness.exs` | Refuses a ledger that already holds a run. Pushes the definition and creates a per-minute `heartbeat` cron trigger, then writes `plan.json` (its start and every planned item) before any work goes out. Each item is written to `expected.jsonl` before it is sent. The harness answers questions after a delay, sends duplicate and stale replies (a reply that never reaches core is recorded with its transport error), records what it sees and its own heartbeat, and writes `done.json`, then a final snapshot. Work comes from `SCENARIO` (a JSON list) or from a seeded mix (`SEED`, `WORK_EVERY_S`, `DURATION_S`) whose every deadline falls inside the duration. |
| Snapshots | `runs-latest.json`, `runs-final.json`: `{taken_at, complete, data}`. `GET /api/v2/runs` returns only the newest `limit` rows, with no cursor, so a snapshot is built from one query per active status, plus each run the harness started or the worker's effects name, fetched by id (terminal rows cached). It is `complete: false` if a status query came back full or a fetch failed. |
| `faults.py` | The fault driver, on the host. Each fault is logged to `faults.jsonl` with a `fault_id` before it acts, then `fault_done` or `fault_error` with the same id. It runs `kill_worker`, `stop_worker`, `start_worker` (an action, not a fault), `restart_core` (`docker kill -s KILL`, then start, then wait for the API), `core_first_worker_last`, and `kill_subagent`. An `inspect` step logs a read-only expression evaluated on the node. It takes `--scenario FILE` (exits 1 on the first failed step), or `--random --seed N --hours H --per-hour R` (logs a failure and goes on). |
| `kill_subagent.exs` | What `kill_subagent` runs on the node (`--rpc-eval`). Its target is a run the harness saw waiting and has not seen end, in that run's actual conversation (a scenario names the work item). It kills only a process parked (`:waiting`) on that run, confirms it is dead, and prints counts. No such process, or an unconfirmed kill, is a failed fault. |
| `reconcile.py` | The end-of-day and end-of-run report (below). Exits 1 on any failure, 2 on unreadable input. |
| `smoke.sh`, `smoke.json`, `smoke-faults.json` | The smoke run. |
| `test_rehearsal.py`, `harness_check.exs`, `test/fault_injection/rehearsal_kill_test.exs` | Offline tests of the above (below). |

### Running the smoke run

```bash
test/rehearsal/smoke.sh /some/empty/dir
```

It needs `.env` (throwaway `POSTGRES_*` and `SECRET_KEY_BASE`), Docker and
host `python3`. The output directory must be new or empty. Each run gets
its own compose project, `norns-fault-injection-smoke-<random>` (not
overridable; a name already in use stops the run untouched), a random
API key and cookie, a fresh database, and a fresh build of core (several
minutes; nothing is shared with the test project or another run). It
starts core, worker and harness, and plays `smoke-faults.json`. It then
waits for the harness container to exit, for at most the run's duration,
plus quiesce, plus 10 minutes. It reconciles with `--final
--expect-faults test/rehearsal/smoke-faults.json` into `report.json`. On any exit it saves `stack.log` and removes its own
project's containers and volumes.

It exits 0 only when the driver, the harness and the reconciliation all
succeed. Otherwise: 2 a reused directory or project name, 3 the build, 4 the driver, 5
the harness (failed, died, left no ledger, or timed out), else the
reconciliation's status.

The smoke faults, in order:

1. Kill the worker after the first effect, and bring it back 10 s later.
2. Kill core with an approval parked.
3. Kill the worker and core together while `slow_effect` is in flight.
   Core comes back first, and the worker 30 s later.
4. Kill the subagent process that holds a parked approval, with the node
   up.

### Smoke evidence (`e18bd2d`, 2026-12-23)

Three full runs. smoke4 and smoke5 used the first worker; smoke6 used the
worker fixed below. smoke6's report, abridged:

```
failures: missing steward heartbeats: 1 gap(s)
          1 effect(s) delivered without an idempotency key
          1 expected work item(s) missing effects (run ended or past deadline)
          1 work item(s) with more effects than expected
          2 reply outcome(s) differ from the contract
          1 unanswered wait(s)
api_outages_s [4, 36, 6]   longest_recovery_s 108   steward beats 8, harness 36
```

Each failure is a baseline defect already found by a probe, or a known
limit:

- **P5.1, reproduced across a real restart.** The worker acted on
  `slow_effect` under `run:11:step:1:tool:slow-0:name:slow_effect`. Then
  the worker and core were killed. Core resumed run 11 with no worker
  connected. An `inspect` step showed the re-queued task carrying
  `idempotency_key: nil`. When the worker returned, it got the call with
  no key, could not deduplicate it, and acted again. The result: two
  effects for `sl1`, one of them unkeyed.
- **P1.1.** The stale reply to run 8, sent while run 9 (same conversation)
  was parked, got 202 and answered run 9's question. So `s1b` completed
  "declined" with no effect, and the harness's own answer to it was
  refused.
- **P3.1.** After its process was killed with the node up, `a3`'s reply
  got `409 agent is not running` 13 times over 60 s. The run was still
  `waiting` at the end, and the harness stopped on its quiesce timeout.
- **Heartbeat gap.** The 23:58 cron tick fell inside a 36 s core outage
  and was not run late. A minute's beat lost to downtime is Oban cron
  behaviour, not a contract breach. A long run should allow for it, or
  read it as part of the recovery time. That restart took 35 s to boot,
  against 4–6 s for the others. No cause was found; the host was busy.

What held: every other approval, delegation, wait and effect reconciled
with one effect under one key. The duplicate reply got 409. Both worker
reconnects resumed work. Core recovered parked runs across both kills.
The `wait` crossing a restart completed.

smoke4 and smoke5 also turned up a harness bug, since fixed. A
reconnecting worker can receive its queued tasks in the same read as the
join reply. The first worker dropped them, so `sl1` timed out after 5
minutes ("Tool task timed out — worker may have disconnected"). The
worker now handles messages that arrive with the join. A worker also has
to name its Agents at join: without `agents` it serves only the account's
Default Agent, and the steward's tasks waited unserved.

### Integration smoke (`1537a66`, 2026-12-24)

This is the same smoke run, against the integration copy with #203 and
#206. Reconcile still exits 1, with one failure left besides the beat
gap below:

| | smoke6 (`e18bd2d`) | integration |
|---|---|---|
| Unkeyed effects | 1 (`sl1`) | 0 |
| Duplicate effects per key | 0 (the repeat had no key) | 0. `sl1` was redelivered with its key after core-first, worker-last, and the worker answered `duplicate` |
| Extra or missing work | `sl1` +1, `s1b` −1 | none |
| Stale reply (`s1b` → run 8) | 202, answered the next run | 409. `s1b`'s own answer was accepted, and it got its effect |
| Duplicate reply (`a1`) | 409 | 409 |
| Subagent killed, node up (`a3`) | 409 ×13, stuck `waiting` | the same: 409 ×13, stuck `waiting` (P3.1, still open) |
| Steward beats lost | 1 (23:58) | 2 (16:01 and 16:03, each within 30 s of a core boot) |

**Lost cron minutes (runtime behaviour, not a contract breach).** Oban's
job table shows no `TriggerScheduler` job for the minute after each core
boot (16:01 and 16:03 in this run, 23:58 in smoke6). The scheduler
documents that "a missed minute is a missed firing". The likely cause is
that Cron enqueues only on the Oban leader, and leadership is not yet
held that soon after a kill. That is unconfirmed. The contract says
nothing about catching up cron firings. A trigger whose minute falls in
the first minute after a crash is skipped without notice. The lost beat
also inflates the recovery figures (72–93 s, measured from fault to next
beat).

**Harness fix.** Reconcile flagged a heartbeat gap only when it exceeded
twice the interval, so one lost beat (a 120 s gap) went unflagged. It
now flags gaps over 1.5 intervals. A beat lost before the first beat of
the window, here 16:01, is still not counted.

### #217 candidate (`bdfcb92`, 2026-12-25)

`bdfcb92` is run-recovery (#217) with main `31539c6` merged in. It was
checked with this harness in throwaway copies: `3374638` (`bdfcb92` +
`4e151d3`), against `b201973` (`31539c6` + `e6a11a4`).

- Probes: P3.1, P3.2 and P2.1 pass on #217 with each of seeds 0–2, and
  fail on main. P3.3 fails on both.
- At first P3.2 failed on #217, because recovery sends the pending call
  again under the same key and the probe never answered it. The probe now
  does (`4e151d3`).
- Fault-injection CI: 35 tests, 0 failures, with each of seeds 1–3.
- Full suite: 1344 tests, 0 failures, 10 excluded.
- Smoke, with the host kept awake (an earlier run the host slept through
  is void):
  - all five faults were carried out, including a subagent killed while
    parked on an approval, which recovered in 18 s and completed;
  - every reply had the contract's status;
  - there was one effect per key and no missing or stranded work;
  - all 11 runs completed.
- The only reconcile failure is the cron minute lost after each core
  boot, as before #217.

### Running the 72-hour version (not started)

Use a separate compose project and a fresh database. The same overlay
works. Run the harness in generated mode:

```bash
export REHEARSAL_DIR=$PWD/test/rehearsal LEDGER_DIR=/path/ledger STATE_DIR=/path/state
export REHEARSAL_KEY=nrs_rehearsal_$(openssl rand -hex 16) REHEARSAL_COOKIE=$(openssl rand -hex 16)
export HARNESS_SCENARIO= SEED=1 WORK_EVERY_S=120 DURATION_S=255600 QUIESCE_S=3600 SNAPSHOT_S=600
set -a; . ./.env; set +a
dc() { docker compose -p norns-rehearsal -f docker-compose.yml -f test/rehearsal/compose.rehearsal.yml "$@"; }
dc up -d db
dc run --rm --no-deps -T app sh -c 'mix deps.get && mix ecto.drop --force --force-drop && mix ecto.create && mix compile'
dc up -d app worker harness
python3 test/rehearsal/faults.py --ledger "$LEDGER_DIR" --project norns-rehearsal \
  -f docker-compose.yml -f test/rehearsal/compose.rehearsal.yml --random --seed 1 --hours 71 --per-hour 3
```

`DURATION_S=255600` is 71 hours of new work. The last hour drains it.
Generated items mix effects, approvals answered after 30 s, 10 min, 2 h or
7 h (10% replied twice, about 5% preceded by a stale reply to the previous
run in the same conversation; a chain of such items shares one
conversation), delegations, waits of up to an hour, and
slow effects of up to 2 minutes.

Every planned item fits inside `DURATION_S`: an approval delay, wait or
slow effect that would run past it is replaced by the longest that fits,
and nothing is planned in the last 16 minutes. 71 hours at one item
every 2 minutes, plus 4,260 heartbeat runs and the delegations' children,
is well past the API's newest 5,000 rows. That is why snapshots are built
per status and by id, and are marked incomplete if a query could have
been cut off.

Reconcile each day, and once at the end:

```bash
python3 -I test/rehearsal/reconcile.py "$LEDGER_DIR" "$LEDGER_DIR/runs-latest.json" \
  --since 2026-12-24T00:00:00Z --until 2026-12-25T00:00:00Z --heartbeat-every 60
python3 -I test/rehearsal/reconcile.py "$LEDGER_DIR" "$LEDGER_DIR/runs-final.json" --heartbeat-every 60 --final \
  --min-faults 150
```

At `--final`, at least one fault must have been carried out (`--min-faults`,
default 1; 0 for a run without faults), so a run whose driver never ran
or whose `faults.jsonl` was lost cannot pass. About 213 faults are
expected over 71 hours at 3 an hour; 150 leaves room for chance and for
skipped subagent kills. A scenario run passes `--expect-faults FILE`
instead: its faults (not actions such as `start_worker`) must each have
finished, in order.

Evidence is bounded. The snapshot's `taken_at` (or `--until`, if
earlier) is the cutoff, and no ledger line at or after it is read, so a
later report from the same snapshot gives the same verdict. Windowed
checks (beats, faults) start at `--since`, or else at the plan's start.
`--until` only bounds the ledger: the snapshot's rows are still as of its
`taken_at`, so take one near the day's end.

It fails on:

- no `plan.json`, or a snapshot not marked complete;
- a heartbeat gap over 1.5 intervals, for either source, from the start;
- a fault that failed or never finished (any unfinished one at
  `--final`), or one with no recovery;
- an effect for unplanned work, or by a run other than its item's: a
  direct item's own run only; a delegation's child only (`parent_run_id`
  is the item's run), and at `--final` a completed one;
- at `--final`, a child of an expected run still active;
- fewer faults carried out than `--min-faults` (1 at `--final`), or not
  the ones `--expect-faults` names;
- effects duplicated under one key, or delivered without one;
- planned work not sent by its deadline (at `--final`, at all), expected
  runs missing from the snapshot, missing or extra effects (due at the
  deadline, when the run ends, or at `--final`), and failed runs;
- reply outcomes that differ from the contract, a reply that never
  reached core, and a reply to the wrong run or for unplanned work. An
  answer or duplicate must go to the item's run; a stale reply to its
  target's run, with the item's run the one open. A planned answer,
  duplicate or stale reply with no well-aimed record once its run has
  ended (at `--final`, at all);
- unanswered waits and unexplained active rows;
- at `--final`: any expected run not terminal, or a harness that had not
  finished cleanly before the snapshot.

The report also gives recovery times and API outages.

**Pass:** no failures in the final report. With `0aa2814` plus #203,
expect two kinds of failure:

- each subagent kill leaves a stuck run until the next core kill (P3);
- each core kill near a minute boundary loses that minute's beat.

Decide before starting whether a lost cron minute counts as a failure.
On `e18bd2d`, unkeyed duplicates (P5.1) and misapplied stale replies (P1)
also appear.

### Offline tests

They need no stack and no Norns. They cover the review findings on
`a319e9a` and `aca8699`. `harness_check.exs` is a standalone script, not
named `*_test.exs`: `mix test` would load it and its own `ExUnit.run` and
`System.halt` would hang or end that run. It refuses to load inside a Mix
project, and `test/fault_injection/rehearsal_files_test.exs` fails if
any `*_test.exs` file appears under `test/rehearsal/`.

```bash
python3 -I test/rehearsal/test_rehearsal.py      # host python3, stdlib only
dc run --rm --no-deps -T app elixir test/rehearsal/harness_check.exs
dc run --rm -T -e MIX_ENV=test -e POSTGRES_HOST=db app mix test test/fault_injection/rehearsal_kill_test.exs
```

- `test_rehearsal.py` (44 tests), reconcile: an empty ledger, and a plan
  with no beats, fail. So do a running approval with no effect at
  `--final`, an effect by the wrong run, by a child of a direct item's
  run, by a delegation's parent itself, or by a delegation child of
  another parent, and a delegation child still running at the end. A
  keyed effect for unplanned work fails, as do a missing answer,
  duplicate or stale reply, an answer to another run, a stale reply to
  the wrong target or with the wrong open run, a reply for unplanned
  work, and a reply that never reached core. A final report with no
  faults fails unless `--min-faults 0`, and one whose faults differ from
  the scenario's fails.
  Planned work never sent, failed, unfinished and untracked faults, an
  incomplete snapshot, an absent expected run, one lost beat, and a
  harness that stopped early also fail. Lines appended after the cutoff
  leave the verdict unchanged, and the exit codes are checked.
- `test_rehearsal.py`, faults.py, with the RPC stubbed: the target is the
  wait's actual conversation and run; an ended wait is not a target. An
  empty selection, an unconfirmed kill, an RPC error and garbage output
  are each a `fault_error` with no `fault_done`. A failed scenario exits
  1.
- `test_rehearsal.py`, smoke.sh, with `docker`, the driver and reconcile
  stubbed: success exits 0. A failed driver, build or reconciliation
  propagates. A reused output directory is refused before anything runs.
  A harness that died is caught at once, and one that never exits is
  given up on. Cleanup removes only the run's own project: a
  `SMOKE_PROJECT` override is ignored, and a generated name already in
  use stops the run before any `up`, `run` or `down`. The final
  reconciliation is given the scenario's faults.
- `harness_check.exs` (9 tests): a stale item and its target share one
  conversation, along chains of stale items too, over 20 seeds (the old
  code put `g311` in `pair-310` and its target `g310` in `g310`, so the
  stale reply was a trivial 409 from an unrelated conversation). Every
  generated item's deadline falls
  inside a 71-hour run (5 seeds), with long approvals and waits still
  planned where they fit. A snapshot of a 6,200-run account holds the
  harness's oldest runs and every active row, and is marked incomplete
  when a query comes back full or a fetch fails. A used ledger is
  refused.
- `rehearsal_kill_test.exs` (3 tests) runs `kill_subagent.exs` against a
  real parked subagent: it kills and confirms; with an unknown
  conversation it selects nothing; it leaves alone a process not parked
  on the given run.

The smoke evidence above predates these changes. Its reports came from
the earlier reconcile, which would pass an empty ledger and did not check
run identity or planned replies. The findings recorded there were also
read straight from the ledgers, but those smoke runs have not been
repeated with this harness.

### Limitations

- Core runs from the dev image as `MIX_ENV=prod mix phx.server`, not as a
  release. Boot includes `mix ecto.migrate` and Mix startup. The missing
  static manifest error at boot is harmless.
- The model is scripted, so no provider latency, errors or token limits
  are exercised.
- The heartbeat has a granularity of one minute (cron). A beat that falls
  in an outage is lost, not run late.
- `kill_subagent` needs the node name and cookie, and an `elixir` on the
  app container to make the RPC.
- Core logs socket connect params, including the worker's token. The
  rehearsal key is throwaway; a long run should not reuse a real key.
- Each smoke run builds core from scratch in its own project, which
  takes several minutes before anything is timed.
- A daily reconcile with `--until` bounds the ledger but not the
  snapshot's rows, which are as of the snapshot.
- In `--random`, a target can stop waiting between the check and the
  kill. That is logged as a failed fault and fails the run, rather than
  being skipped.
- The driver runs on the host and the harness in Docker, so their
  timestamps come from two clocks. After the host sleeps, the Docker VM's
  clock can lag by minutes until it resyncs. The driver therefore spots
  core coming back by the position of the harness's `api_up`, not by its
  time. Reconcile still compares fault times with harness rows, so a run
  the host slept through is not evidence: keep the host awake for one
  (`caffeinate -i` on macOS).
- One worker only. The plan's second, non-deduplicating worker (to show
  what the key alone buys) is a `WORKER_DEDUPE=false` service, not yet
  added. A drain fault, and the database outages and multi-node setups
  listed above, are not driven.

### Blockers before the 72-hour run

None in the harness. To decide first:

- whether to run before or after a P3 fix (process death with the node
  up). Before means every `kill_subagent` fault leaves a stuck run;
- whether a cron minute lost to a core restart counts as a failure;
- where the ledger lives for three days: a durable host directory, not a
  temp dir.
