# Run recovery: one active run per conversation, and work that survives process death

Stage one of guarantees 2 and 3 in the reliability contract (`docs/reliability.md`
on the review thread). This stage adds tests and a design only: no runtime change
and no migration. The runtime half touches `Norns.Subagents.Process`, which the
durable-transitions work also changes, so it waits for that contract.

Baseline: `ca78c86`. Tests: `test/norns/subagents/process_death_test.exs`.
The tests tagged `:known_defect` assert the guarantee and fail on the baseline.
They are excluded by default (`test/test_helper.exs`). Run them with
`mix test test/norns/subagents/process_death_test.exs --include known_defect`.

## What the baseline does

Each test kills one supervised subagent process with `:kill` while the node, the
database and the test worker stay up. The results were the same on seeds 0, 1
and 2: the 3 untagged tests pass and the 8 `:known_defect` tests fail.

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
   runs once, from `Application.start/2`. Today, recovery takes as long as the
   wait for the next deploy or reboot.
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

## Minimal design

### A. Constraint: one active run per conversation

```sql
CREATE UNIQUE INDEX CONCURRENTLY runs_one_active_per_conversation
  ON runs (conversation_id)
  WHERE status IN ('pending', 'running', 'waiting');
```

* Rows with a NULL `conversation_id` (from before conversations) are outside
  the index. Every current writer sets a conversation: `start_run` loads one
  first, and fork makes a unique one.
* Add `unique_constraint(:conversation_id, name: :runs_one_active_per_conversation)`
  to `Run.changeset/2`. `start_run/3` then turns the violation into
  `{:error, :busy}` instead of crashing on the match.
* Reorder steer so the old run is marked `superseded` before the new run is
  inserted. Wrap both in one `Repo.transaction` so they commit together.
  Superseded-by needs the successor's ID, so update `superseded_by_run_id`
  after the insert, inside the same transaction.

**Existing rows.** Production may already have duplicates, from the races above.
The migration must not decide which run wins, so release it in two steps:

1. A release task (`Norns.Release.reconcile_active_runs/0`, dry-run by default)
   lists every conversation with more than one active row. For each one it
   keeps the run a live process holds, or else the newest. Each other row gets
   a `run_failed` event with policy code `orphaned_duplicate`, metadata
   recording the run it lost to, and the usual failure notifications, the same
   path `Runs.Cancel.cancel_orphan/1` uses. Run it with the dry-run output
   reviewed first.
2. The migration counts the duplicates. If any remain, it raises with the
   count and the query below, so a deploy cannot half-apply.

```sql
SELECT conversation_id, array_agg(id ORDER BY id), array_agg(status ORDER BY id)
FROM runs WHERE status IN ('pending','running','waiting') AND conversation_id IS NOT NULL
GROUP BY conversation_id HAVING count(*) > 1;
```

Use `CONCURRENTLY` (with `@disable_ddl_transaction` and `@disable_migration_lock`).
Then the build does not lock `runs` for writes.

### B. A process adopts the conversation's active run (touches `process.ex`)

In `init/1`, when there is no `resume_run_id`, load the conversation and look
for its active run (`Runs.active_run(conversation_id)`, served by the partial
index). If one exists, continue with `{:resume, id}`, exactly as boot recovery
does. `handle_continue` runs before the process takes any call, so a send
that started the process meets the resumed state:

* a parked run takes the message as its answer (the documented policy for a
  person's message while `ask_human` is open);
* a working run applies its input policy (`queue`, `steer` or `interrupt`);
* launches, triggers and notices are still refused as `:busy`.

This one change makes `ensure_started` safe, and makes resume and send race
harmlessly. Whichever starts the process, the process holds the original run.

### C. Address by run ID (touches `process.ex` and `Registry`)

`reply_to_human`, `credential_connected` and `cancel` take the run ID, and the
process answers only for `state.run.id`. A mismatch returns
`{:error, :not_waiting}` and writes nothing. Agree the exact error with the
guarantee 1 owner. Their stale-reply rules sit on the same call.

### D. Recovering while the node is up (outside `process.ex`)

Keep `restart: :temporary`. A `:transient` restart would reuse the original
child spec, and a crash loop would trip the `DynamicSupervisor`'s restart
intensity, killing every subagent process. Add a small `Norns.Subagents.Recovery`
GenServer instead:

* `Registry.start_subagent/3` and `resume_subagent/4` register each new pid
  with it, and it monitors them.
* On `:DOWN` with a reason other than `:normal` or `:shutdown`, or `{:shutdown, _}`
  (`stop_all`, archive), it schedules a resume of that conversation's active
  run. It starts at 0 ms and backs off up to about 30 s. After N attempts per
  run within a window, it fails the run `terminal` with code
  `recovery_exhausted`, so a poison run ends instead of looping.
* Every 60 s, a sweep runs `resume_orphans/0`, which catches a missed `:DOWN`
  (for example after the watcher itself restarted).

`resume_orphans/0` changes as follows:

* include `pending`;
* check the holder by run (`get_state(pid).run_id == run.id`), not by
  conversation;
* treat `{:already_started, pid}` as success when that pid holds the run;
* once A exists, never meet two candidates in one conversation.

Expected recovery time is the backoff (about 0 s for a first death), and
at most the sweep interval if a `:DOWN` is missed. The tests should assert
under 3 s.

### What stays as it is

Input policies are unchanged. A message to a conversation that is working is
still taken in, steered or refused by the same rules. The only difference is
that the run it meets is the durable one, not a fresh idle process.

## Built so far (wave 1: database and reconciliation)

* `Norns.Runs.ActiveRuns` contains the duplicate audit, the reconcile, the
  index SQL and `conflict?/1`. `audit/0` is read-only. `reconcile/1` is a dry
  run unless called with `apply: true`. It also accepts `plans:` from an
  earlier audit, so an operator applies exactly what they reviewed. The run
  it keeps is chosen in this order: the run a live process holds, then the
  newest `running` or `waiting` run, then the newest run. `pending` runs
  count as active. Each other run is ended with a `run_failed` event (code
  `orphaned_duplicate`, recording `kept_run_id`), written in one transaction
  with its row under the run's append lock. It notifies only in-node
  listeners: no webhooks and no connection replies.
* Guards, re-checked before each write:
  * A run whose row is already terminal is skipped as `:already_ended`.
  * A run held by a live process, or by one that does not answer, is
    skipped as `:live_owner`. This check runs outside the lock, because the
    holder may itself be waiting on that lock.
  * A run whose log already ended under an active row gets its row brought
    in line, with no second event (`:row_aligned`).
  * Applying a second time changes nothing.
* `Norns.Release.audit_active_runs/0` and `reconcile_active_runs/1` are the
  operator entry points.
* `Run.changeset/2` has a `unique_constraint` on the index. It is inert until
  the index exists.
* The migration is in `priv/repo/staged_migrations/`, outside the migrations
  path, so neither `mix ecto.migrate` nor `Release.migrate/0` runs it. It
  refuses to run while duplicates remain, drops an invalid index left by a
  failed concurrent build, and builds the index `CONCURRENTLY`.
* Tests are in `test/norns/runs/active_runs_test.exs` and run on disposable
  fixtures. Tests that need the index build it inside their own sandbox
  transaction.

**Why the index is staged.** I built the index on the local test database
and ran the full suite against it. Three steer tests in
`process_steer_test.exs` crash with a `MatchError` in `start_run/3`, because
the successor insert hits the constraint. The other failures were the
ActiveRuns fixtures, which need duplicates to exist. The index was dropped
again afterwards.

**Terminal-write contract.** The durable-transitions worktree has
`Runs.end_run/4` uncommitted. It appends the event and updates the row in one
transaction under the append lock, refuses a second end with
`{:error, :ended}`, and handles a row-only write with `event: nil` using
`terminal_attrs/1`. Reconcile mirrors that contract in private functions.
Once `end_run/4` and `terminal_event/1` are on main, those functions should
be replaced with calls to them.

## Deployment order

1. **This change: ActiveRuns, release tasks, changeset constraint.** No
   schema change and no behaviour change. It can ship on its own.
2. **Audit.** Run `bin/norns eval 'Norns.Release.audit_active_runs()'` and
   review the output. It is read-only. Then run the dry-run reconcile.
3. **Prerequisites in `process.ex`** (after durable transitions):
   * Steer writes the old run's `superseded` status before it inserts the
     successor, in one transaction, then sets `superseded_by_run_id`.
   * `start_run/3` answers `{:error, :busy}` when `ActiveRuns.conflict?/1`
     is true, instead of crashing on `{:ok, run} =`.
   * The steer tests pass with the index built.
   * `Runs.end_run/4` lands. Resume settles a run whose log has ended, which
     covers a process resuming a run between reconcile's live-owner check
     and its write.
4. **Reconcile.** Run `reconcile_active_runs(apply: true)` and repeat it
   until it reports nothing to do. Run it in the same deploy window as step 5,
   because the runtime can create new duplicates until the index exists.
5. **Index.** Move the staged migration into `priv/repo/migrations/` with a
   fresh timestamp and deploy. The migration refuses to run if step 4 left
   any duplicates.
6. **Next stage.** Have the process adopt the conversation's active run (B),
   address runs by ID (C, with guarantee 1), and add the recovery watcher
   and sweep (D). As each fix lands, remove `:known_defect` from the tests
   it makes pass. Add a node-restart test that records recovery time.

## Risks and open questions

* **Archive.** `Registry.stop_all/2` stops the processes but leaves their runs
  active, so boot recovery resumes runs of an archived subagent. That is
  guarantee 4 or 6 territory. It needs to settle with A, or the reconcile
  task will keep finding these rows.
* **NULL conversation.** `Registry.conversation_key_for/1` maps a NULL
  `conversation_id` to `"default"`, which can collide with a real `"default"`
  conversation. Legacy rows only, but recovery could pair the wrong run and
  process.
* **Window between reconcile and index.** The runtime can create a new
  duplicate after step 4. The migration then refuses to run, so the deploy
  fails safe, but steps 4 and 5 still need to be close together.
* **Backstop limits.** A constraint violation in `start_run` becomes `:busy`,
  so a caller that retried forever would now see `409` where it used to get a
  duplicate run. That is intended, but API clients should know.
* **A loser's effects.** A duplicate failed by reconcile may have dispatched
  tool calls. Its `run_failed` must not re-dispatch them, and it does not,
  because reconcile writes no tool events.
* **Not covered yet.** Node restart with recovery-time measurement. Death during
  `awaiting_llm` with a late `task_result` (guarantee 7 overlap). Death
  mid-debounce. Steer racing a resume. Two nodes, which is out of scope for the
  single-node contract.
