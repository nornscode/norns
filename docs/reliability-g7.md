# Guarantee 7: accounting belongs to the run

Contract `docs/reliability.md` (review-norns-asta). Stage one (tests and
analysis) measured `ca78c86`. Wave 1, on `e18bd2d`, fixes defects 1–3 below.
Defects 4 and 5 and idle eviction are left to their owners.

Tests: `test/norns/subagents/process_accounting_test.exs`. Tests tagged
`:open_defect` assert the contract and fail on the baseline. They are
excluded by default (`test/test_helper.exs`). Run them with
`mix test --only open_defect`. Probe: `test/probes/idle_process_probe.exs`
(header has the commands).

## 6e52f77 (token carry-over), verified

`start_run/3` zeroes `input_tokens`/`output_tokens`, and every run start
goes through it: message, steer successor, interjected follow-up, trigger,
launch. Replay sets the counters from the run's own `llm_response` and
`context_compacted` events. Passing tests cover three runs in one process
(multi-step, a run failed by max_steps after paying, a plain run), a run
resumed after `:kill` followed by the next run in the resumed process,
rebuilding twice from a finished log, steer supersede with a late answer,
and a parked run answered after a quiet period. Row, events and
`Limits.record_usage` all carry the subagent's account and Agent across
reuse.

## Defects (reproduced on ca78c86, seeds 0, 1 and 2)

Status after wave 1: 1, 2 and 3 are fixed and their tests are ordinary CI
tests. 4 belongs to recovery and 5 to tenant isolation; both are still
tagged `:open_defect`.

1. **Cancel drops a late LLM answer.** `{:cancel, run_id}` clears
   `pending_llm_task` without adding it to `abandoned_llm`, so the paid
   answer is ignored: no event, no columns, no `record_usage`. Supersede
   records the same case.
2. **An LLM timeout under `retry_last_step` wedges the run.** The
   `{:task_timeout, id}` clause calls `handle_llm_error` while the state is
   still `:awaiting_llm` with the old task pending. The scheduled
   `{:retry_llm, _}` needs `:running` and is ignored, so the run stays
   `running` with no timer. If the first call answers late it is accepted
   (with `step` already decremented). If it never answers, the run hangs
   until the node restarts. This also falls under guarantee 3.
3. **A timed-out call that answers after its retry is not counted.** It
   depends on fixing 2. Under `on_failure: stop` the late answer is also
   dropped (a passing test checks that it never lands on the next run).
4. **A call in flight when its process dies is never recorded.** The
   answer goes to the dead pid, and the resumed process re-dispatches.
   This needs a recovery owner (see blockers).
5. **The process trusts its `account_id` option.** `init/1` loads the
   subagent unscoped and never compares `subagent.account_id`. Run rows get
   the caller's account with the subagent's Agent. No API path is known to
   reach this, because every caller passes the account of a scoped record.
   This overlaps guarantee 6.

Seen in reading, without a test yet:

- `add_usage` writes the columns before the `llm_response` append. Two
  separate writes, so a crash between them leaves the row ahead of the log
  until the next call overwrites it from replayed (lower) totals.
- `prune_abandoned` silently forgets every in-flight superseded call once
  32 are outstanding.
- `finish_run` leaves `pending_llm_task`, `pending_tool_tasks`,
  `pending_subagents` and `pending_wait` set after some failure paths. It is
  harmless today because handlers match on status and task ids are unique.
  It matters once anything decides "is this process quiescent?".

## Idle retention, measured

Nothing stops an idle subagent process. `Registry.send_message` with no
conversation key mints `run_<n>`, so every keyless API, dashboard, hook or
trigger send leaves a permanent process. Only node restart or archive
removes them.

Probe, `ca78c86`, test container, disposable `norns_test_probe`, real pool
(20), concurrency 8, 10,000 keyless conversations plus 5 parked on
`ask_human`, 10 s quiet:

| point | subagent processes | their heap | BEAM total |
|---|---|---|---|
| baseline | 0 | 0 | 82 MB |
| after work (234 s) | 10,005 | 580 MB (58 KB mean, 143 KB max) | 726 MB |
| after 10 s quiet | 10,005 | 580 MB | 726 MB |
| after forced GC | 10,005 | 138 MB (13.8 KB each) | 278 MB |

Idle processes get no messages, so they never collect garbage. About 75%
of their heap is garbage that is never reclaimed. The rest grows linearly
and without bound. All 5 parked runs were answerable after the quiet period.
Run rows: 10,000 completed, 5 waiting, none stray.

## Minimal cleanup design (for stage two, once recovery ownership is settled)

- **Idle exit.** `finish_run/1`, the `:interrupt` supersede branch and a
  fresh `init/1` arm `Process.send_after(self(), {:idle_check, gen},
  idle_ms)`, with `gen` bumped by `start_run/3`. On a matching check the
  process exits `:normal` only if it is quiescent: `status: :idle`,
  `interjections == []`, `abandoned_llm == %{}` and no timer. Otherwise it
  re-arms. `restart: :temporary` already keeps the supervisor from
  restarting it. Conversation, summary and token estimate are already
  persisted, and the next send reloads them (`load_conversation_state`).
  Config `config :norns, Norns.Subagents.Process, idle_ms: ...`, off in
  tests by default.
- **Hibernate first.** Return `:hibernate` from the idle check before the
  exit deadline (or after a short idle). That alone reclaims the about 75%
  garbage, with no lifecycle risk.
- **Never reap parked work.** `:waiting`, `:waiting_timer`, `:debouncing`
  and anything awaiting a worker or child stay. `reply_to_human`,
  `credential_connected` and `cancel` need the live process, and only boot
  resumes a parked run today.
- **Send race.** `Registry.send_message` catches an exit from a process
  that stopped between lookup and call (`:normal`/`:noproc`) and retries
  `ensure_started` once.
- **Clear transient state on finish.** `finish_run` nils the pending
  fields, so quiescence is a check on state and not an inference.

Accounting fixes:

- Done in wave 1. Cancel and both timeout clauses (LLM and compaction) put
  the in-flight task into `abandoned_llm` as `{run id, step, reason}`. The
  LLM timeout also sets `status: :running, pending_llm_task: nil` before
  `handle_llm_error`. A late answer is logged as `llm_response` with
  `"late" => reason`, and replay skips it. When the run is still the
  process's own, its usage goes through `add_usage`, so the run's next
  call doesn't overwrite it.
- Make columns equal the log by construction. `Runs.append_event`
  increments `runs.input_tokens/output_tokens` inside its transaction for
  `llm_response` and `context_compacted`, and the process stops writing
  the columns. This removes the write-order window and the
  read-modify-write in `record_abandoned_llm`.
- `init/1` stops with `:account_mismatch` when the subagent is not the
  account's (defect 5).

## Blockers and readiness

- **Recovery ownership (blocks defect 4 and idle exit).** Someone has to
  own runs whose process is gone without a node restart. Today only boot
  does (`ResumeSubagents`). Until that owner exists (on-demand resume in
  `Registry`, a periodic sweep, or `WorkerRegistry` recording results for
  dead owners), idle exit must stay limited to strictly quiescent
  processes, and a late answer for a dead process has nowhere to land.
  Guarantee 3 owns this decision.
- Defects 1, 2, 3 and 5 and hibernation are independent of that decision
  and ready to fix against the tests here.
- Not yet tested: compaction usage across replay, late answers on a
  compaction task after cancel, and node-restart (as opposed to
  process-kill) replay timing.
