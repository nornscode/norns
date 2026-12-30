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

## Idle cleanup (local follow-up, not in #215; waits on recovery)

Built in `Norns.Subagents.Process` (moduledoc "Idle lifecycle"):

- Every `idle_check_ms` (30 s) a quiescent process (`:idle`, nothing taken
  in, no steer or debounce) hibernates. Once it has been quiescent for
  `idle_stop_ms` (15 min; nil means never) it stops with `:normal`.
  `restart: :temporary` means nothing restarts it. A new run or a message
  into the conversation resets the idle time.
- It never stops while a run is under way or parked (`ask_human`, `wait`,
  a child, a worker), or while a message waits in its mailbox.
- **Late usage on an idle stop.** Abandoned LLM calls do not hold the
  process. Before it stops it takes back any still queued (never sent, so
  free), hands the rest to `Norns.Subagents.LateUsage`, and has
  `WorkerRegistry.redirect/2` send their answers there. An answer the
  registry sent before the redirect is already in the mailbox and is
  logged by the process. Either way it is one `llm_response` marked
  `late`, usage only, and the columns are raised in place. A call that
  never answers is forgotten with a warning after `wait_ms` (1 h).
- **Death is a different case.** A process that dies hands nothing on. Its
  answer reaches a dead pid, and the registry now warns ("arrived after its
  subagent process died") with the usage it drops. Recording that usage is
  left to recovery (below).
- `finish_run` clears every pending field and the task timer, so
  quiescence is read from state, not inferred.
- **Send race.** `:normal` is the only reason the process stops on its own,
  and only between messages. A call that meets that exit (or `:noproc`) was
  never served, so `Registry.send_message` starts a new process and sends
  again, up to 3 tries. A call already in the mailbox is served by the old
  process, which does not stop then.
- **History.** The conversation's messages, summary and token estimate are
  already saved. A fresh process seeds `last_input_tokens` from
  `token_estimate`, so the turn after one over `compact_at` compacts first,
  as a live process does. A rollover now clears `last_input_tokens`, so the
  count from before it never compacts the kept history.

Boundary with recovery (`docs/run-recovery.md`, #217): its
watcher resumes on abnormal `:DOWN` only, so an idle `:normal`
exit is never resumed. Its adopt-on-init only matters when the
conversation has an active run, and an idle process holds none. Nothing
here resumes, sweeps or adopts runs.

Pre and post, 10,000 keyless conversations plus 5 parked, 10 s quiet,
concurrency 8, disposable `norns_test_probe`, real pool. Pre is `5a660a6`.
Hibernate and eviction use this branch's code with `idle_check_ms` 1 s:

| run | processes after quiet | their heap after quiet | BEAM total after quiet | parked answered | history kept |
|---|---|---|---|---|---|
| pre (no idle lifecycle) | 10,005 | 593.5 MB (59 KB each) | 744 MB | 5/5 | 3/3 |
| hibernate only (`idle_stop_ms` nil) | 10,005 | 52.4 MB (5.2 KB each) | 196 MB | 5/5 | 3/3 |
| hibernate + stop at 5 s | 5 (the parked ones) | 0.4 MB | 135 MB | 5/5 | 3/3 |

Even after a forced GC, the pre run still holds 138 MB, which is the live
floor without eviction. Hibernation goes below it (5.2 KB per process)
because a hibernated process shrinks its heap to its live data. Throughput
was unchanged: 276 s pre, 267 s and 295 s post.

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

- **Recovery ownership (blocks defect 4; idle exit is held back from
  #215 until recovery lands).** Someone has to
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
