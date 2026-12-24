# Run recovery: one active run per conversation, and work that survives process death

Guarantees 2 and 3 of the reliability contract (`docs/reliability.md` on the
review thread). It builds on the terminal-write API from #207
(`docs/terminal-writes.md`).

Tests: `test/norns/subagents/process_death_test.exs` (process death, races,
ownership, pause, archive, cancellation, steer) and
`test/norns/runs/active_runs_test.exs` (audit, reconciliation, index). Both
run in the default suite.

## What the baseline does

Each test kills one supervised subagent process with `:kill` while the node, the
database and the test worker stay up. On the baseline, with seeds 0, 1 and 2,
the 3 tests that pinned existing behaviour passed and the 8 that asserted
the guarantees failed. With this change they all pass, the first one in its
inverted form: the killed process now comes back.

| Test | Observed on `ca78c86` |
|---|---|
| baseline: killed process is not restarted | Passes. Nothing restarts the process, the row stays `waiting`, and `reply_to_human` returns `{:error, :not_running}`. |
| baseline: boot recovery re-parks, a later send answers | Passes. `resume_orphans/0` re-asks the question and the send answers the original run. There are 2 `llm_request` events and no repeated model call. |
| baseline: two live senders | Passes. The second sender gets `:busy` and only one run exists. |
| original question answerable after an isolated death | Fails. No `waiting_for_user` comes back, so the question is lost until the node reboots. |
| wait keeps its deadline | Fails. The timer dies with the process and the run never finishes. |
| pending child keeps its identity | Fails. Nothing resumes the parent. The child finishes and the parent row stays `running`. |
| a send after the death answers the parked run | Fails. It opens run N+1 and the parked run N stays `waiting`. |
| send first, then boot recovery | Fails. 2 active rows remain in one conversation. |
| two senders racing recovery | Fails. One active row survives, but it is the orphan. The live process holds a different run, which has already finished. |
| reply for a dead run | Fails. `reply_to_human(old_run)` returns `:ok` and answers the **newer** run's question. |
| boot recovery and a conversation held by another run | Fails. The old run is skipped and stays active with nothing holding it. |

## Root causes, checked against the code

1. **Nothing recovers a run while the node is up.** `Process` is
   `restart: :temporary` (`process.ex:7`). `ResumeSubagents.resume_orphans/0`
   ran once, from `Application.start/2`, so recovery waited for the next
   deploy or reboot.
2. **A fresh process ignores the active run.** `Registry.ensure_started/4`
   starts an idle process from the conversation row. `init/1` never asks the
   database whether the conversation has a run that is `pending`, `running` or
   `waiting`, so the next `send_message` calls `start_run/3` and inserts a
   second active run.
3. **Lookups go by conversation, not by run.** The registry key is
   `{account, subagent, conversation_key}`. `Registry.reply_to_human/3` and
   `credential_connected/4` find the process by conversation key, and the
   process never checks that `state.run.id` is the run the caller named.
   `cancel/2` does check the run ID, and its orphan fallback is correct. The
   reply path overlaps with guarantee 1, so that owner must agree the fix.
4. **Boot recovery is keyed by conversation as well.**
   `orphaned_runs/0` drops any run whose conversation has a live process, even
   when that process holds a different run. It selects only `running` and
   `waiting`, so a run that died between `create_run` (`pending`) and
   `update_run(running)` is never picked up. An `{:error, {:already_started, _}}`
   from `resume_subagent` is logged and then dropped.
5. **The database does not enforce ownership.** The only index on
   `runs.conversation_id` is a plain one. Nothing stops two active rows.
6. **Steer inserts before it supersedes.** `supersede/4` calls `start_run/3`
   and only then calls `mark_superseded/3`. For a moment two runs are active,
   and a uniqueness constraint would make the steer crash on its
   `{:ok, run} =` match.
7. **A parked run broadcasts before it writes the row.** In
   `handle_pause_or_continue/5`, `waiting_for_user` goes out before
   `Runs.update_run(status: "waiting")`. A death in between leaves the row at
   `running` while the log says the run is parked. Replay re-derives the park
   from the log, so recovery is correct, but the row is briefly wrong. The
   tests sync on `get_state/1` before killing for this reason.

Two things already hold once a process resumes, and need no change. Replay keeps
a wait's first `waiting_for_timer` time, so the deadline holds (`Replay.track_wait_start`).
Replay also keeps a pending launch's `child_run_id` and reattaches to that
child (`ProcessSubagentRecoveryTest`). The defect is only that nothing resumes
the process.

## What is built

**Recovery while the node is up.** `Norns.Subagents.Recovery` monitors every
process `Registry` starts. Processes stay `restart: :temporary`, because a
supervisor restart reuses the first child spec, and a run that crashes on
every resume would trip the supervisor's restart intensity and take every
other subagent process down with it. On an exit other than `:normal` or a
shutdown, it resumes the conversation's active run after the next delay in
`backoff_ms`. The defaults are 0 s, 1 s, 5 s, 30 s and 120 s. One more death
within `window_ms` (15 minutes) fails the run as `recovery_exhausted` through
`Runs.Cancel.fail_orphan/2`. Every `sweep_ms` (60 s) it runs
`resume_orphans/0`, which catches a death it missed. Attempts run as tasks,
so the watcher never blocks on the database. Settings live under
`config :norns, Norns.Subagents.Recovery`.

**A process takes up its conversation's active run.** When a process starts
without a run to resume, `init/1` looks for the conversation's active run
and resumes it. An idle process that receives a message while its
conversation has an active run it does not hold resumes that run first. The
message comes back to it after the resume's continues, so it lands on that
run as it would on the run's own process: a parked question takes it as its
answer, a working run applies its input policy, and a launch or trigger is
busy. This is why a send racing a resume is harmless, whichever starts the
process.

**Boot recovery and the sweep work run by run.** They include `pending`
runs, which are moved to `running` when they resume. A process counts as
holding a run only if it holds that run ID. An idle process on the
conversation gets `{:adopt, run_id}`.

**Nothing chooses a winner.** Several places can meet a conversation with
more than one active run:

* `Process` refuses to take any of them up, and a send is `busy`.
* `Recovery` and `resume_orphans/0` log the runs and resume none of them.
* `ActiveRuns.reconcile/1` applies only `plans:` an operator reviewed in a
  dry run. `apply: true` without plans returns `{:error, :plans_required}`.
  It ends losers through `Runs.end_run/4`. It skips a row that is already
  terminal and a run a live process holds, and it brings a row in line with
  an end already in its log.

**Atomic steer.** `steer_over/4` reserves the successor's id, then, in one
transaction:

1. ends the old run with `end_run`, naming the successor;
2. inserts the successor under the reserved id;
3. sets the old run's `superseded_by_run_id`.

The broadcasts follow the commit. A conflict or an old run that has already
ended rolls the whole transaction back, and the message falls back to queue
(`supersede_failed`). `supersede_allowed/1` also refuses when another run is
active, so the fallback happens before the supersede changes any state.

**Competing starts.** `start_run/3` returns `{:error, :busy}` when the
insert fails on the index (`ActiveRuns.conflict?/1`). It no longer crashes
on `{:ok, run} =`. If a process dies during the call, `Registry.send_message/4`
returns `busy` instead of crashing the caller. A timeout still exits, because
the message may yet be taken.

**Pause and archive.** Pause and archive cancel their runs, and that is
unchanged. Recovery and boot never resume a run whose subagent is archived
or whose Agent is paused. Such a run waits until the Agent resumes, and the
next sweep picks it up. A shutdown from `stop_all` is not a death.

**Timers, child runs and cancellation** need nothing new. A resume keeps a
wait's deadline and a pending child's ID (`Replay`). A cancel during the
recovery gap fails the orphan through `end_run`, and the attempt that
follows finds no active run.

## Index rollout (staged)

Tests build the index `runs_one_active_per_conversation` inside their own
sandbox transaction. The full suite also passed with the index built on the
throwaway test database. The only failures were the fixtures that must
create duplicates. The migration stays in `priv/repo/staged_migrations/` for
two reasons:

* An existing database may hold duplicates, and the rollout must not choose
  a winner for them unseen.
* During a rolling deploy, a node still running the old steer would crash
  on the index.

### Deployment order

1. **Deploy this change.** It has no schema change. Recovery, adoption,
   atomic steer and busy handling all work without the index.
2. **Audit.** Run `plans = Norns.Release.audit_active_runs()`, which is
   read-only, and review each conversation's proposed keeper.
3. **Reconcile.** Run
   `Norns.Release.reconcile_active_runs(apply: true, plans: plans)`. Repeat
   steps 2 and 3 until the audit is empty. This change creates no new
   duplicates, so the audit stays empty once every node runs this code.
4. **Promote the index.** In a later deploy, generate a migration with
   `mix ecto.gen.migration one_active_run_per_conversation` and copy in the
   body of the staged file. Its `up` refuses to run while duplicates exist,
   drops an invalid index left by a failed concurrent build, and builds the
   index `CONCURRENTLY`.

## Dependencies

* #207 (`Runs.end_run/4`, `terminal_event/1`, `terminal_attrs/1`) is
  merged, and everything here uses it.
* The approval-integrity branch (guarantee 1) makes `reply_to_human` and
  `credential_connected` check the run ID inside the process. This change
  does not touch those calls. After a death, the next message now meets the
  original run, so a newer run cannot exist to take its answer. A reply
  naming a run that the conversation has moved past is still refused only
  once that branch lands.
* Idle eviction belongs to the lifecycle work (guarantee 7). A process
  stopped deliberately exits with a shutdown, which recovery ignores. An
  eviction must stop processes that way, not kill them.

## Risks and open questions

* **Effects in a resumed step.** A run resumed after its process died
  re-dispatches the calls still open in its log. A worker that deduplicates
  by idempotency key answers a repeated call without redoing it. Any other
  worker may perform the call twice (guarantee 5, `docs/terminal-writes.md`).
* **An LLM call lost in the death.** The answer to a model call that was out
  when the process died arrives for a dead process and is dropped, so the
  resumed run calls the model again. Usage for the dropped answer is not
  logged (guarantee 7).
* **Interjections when a start is refused.** If a run ends with words said
  into it, and its successor's start is refused because another run is
  active, those words are dropped with a warning. The other run's log keeps
  only what was said into it. This needs a stale or duplicate row to happen.
* **Rows without a conversation.** `Registry.conversation_key_for/1` maps a
  NULL `conversation_id` to `"default"`, which can collide with a real
  `"default"` conversation. Only legacy rows have a NULL conversation. They
  are outside the index and the audit.
* **The backstop answers `busy`.** A caller racing another start in the
  same conversation now gets `busy` (409), where it used to get a duplicate
  run.
* **Two nodes.** Recovery and the registry are per node. The single-node
  contract does not cover two nodes, and the index is the only cross-node
  guard.
* **Not covered yet.** A real node restart, which the tests stand in for by
  killing every process and running `resume_orphans/0` (recovery of 3 parked
  runs is asserted under 2 s). Also a death during the debounce window, and
  a steer racing a resume.
