# Terminal writes and replay

How a run ends, how recovery treats a run whose log has ended, and what a
resumed tool call keeps from its first dispatch. Guarantees 4 and 5 of the
reliability contract.

## Ending a run: `Runs.end_run/4`

```elixir
Runs.end_run(run, event, row_attrs, also \\ & &1)
# => {:ok, also_result} | {:error, :ended} | {:error, reason}
```

One transaction holding the run's append lock to the commit:

1. If `event` is given and the log already has a terminal event
   (`run_completed`, `run_failed`, `run_superseded`), roll back with
   `{:error, :ended}`. The first end wins.
2. Append `event`.
3. Update the row with `row_attrs`.
4. Run `also.(updated_run)`. Anything it writes through `Repo` commits or
   rolls back with the end. The subagent process saves the conversation here.

`event` may be nil to bring a row in line with an end already logged.
`Runs.terminal_event/1` returns the first terminal event or nil, and
`Runs.terminal_attrs/1` returns the row fields that event stands for.

Every terminal write goes through `end_run`: `complete_successfully`,
`complete_with_error` (including a cancel through the process),
`mark_superseded`, and `Runs.Cancel`'s orphan path. A new way to end a run
should use it too, or recovery may see an end the row does not show.

## Recovery onto an ended log

`handle_continue({:resume, run_id})` checks `Runs.terminal_event/1` before
it acts on the replayed state. If the log has ended, `settle_ended_run/2`:

- if the row is still active, writes the row with `end_run(run, nil, ...)`
  and, in the same transaction:
  - for `run_completed`, saves the replayed history as the conversation;
  - for `run_failed`, does the same, after adding an `unanswered` error
    result for each call still open (an orphan cancel settles none), so
    the saved history pairs every call. Nothing is logged or sent for them;
  - for `run_superseded`, leaves the conversation to the successor and
    reloads it, with its summary, into the process, so the next turn has
    the messages that interrupted the run.

  Then it enqueues the child notice (not for a superseded run, which sends
  none live either), broadcasts the end once, and goes idle;
- if the row already ended, reloads the saved conversation, goes idle and
  announces nothing.

It sends nothing to the model or a worker. Running it twice gives the same
log, row and conversation. A cancel of a run whose log has already ended
returns `{:error, :finished}` and resumes the run, so this path settles it.

## What this does not own

Recovery and input policy own which run is active in a conversation
(guarantee 2, `docs/run-recovery.md`). A steer ends the old run with
`end_run` and inserts its successor in the same transaction, in that order,
under an id reserved first so the `run_superseded` event can name it.
`end_run` makes each end atomic and refuses a second; it does not enforce one
active run per conversation.

## Effects after the commit (known risk)

These follow the commit, outside the transaction:

- `ChildNotice.enqueue/1` (the lead hearing from a `wait: false` child)
- PubSub broadcasts, which a parent waiting on a child also listens to
- run webhooks and outbound connection replies

A crash between the commit and these loses them: the row has ended, so
recovery never revisits the run. A parent waiting on the child live depends on
the broadcast, and hears the result only if it later resumes and reattaches
(reattach reads the child's row). A `wait: false` lead does not hear it at
all, and webhooks and replies are not resent. Enqueuing the
notice inside the transaction would close the first gap (Oban's insert is
transactional). It is not done here because Oban's `:inline` test mode runs
the job inside the transaction and deadlocks against the lead's process.

## Resumed tool calls keep their dispatch

At first dispatch, the `tool_call` event records `idempotency_key`, `gard`
(the gard the call was sent to, nil for an account-wide worker) and `pack`.
Replay copies these onto the pending call as `idempotency_key`,
`dispatch_gard` and `dispatch_pack`, and a resumed dispatch uses them:

- the key is sent as recorded, so a deduplicating worker can answer;
- the call is routed to the recorded gard;
- policy, pack settings, declared credentials and the idempotency context
  all come from the tool at that destination: the recorded gard's worker's
  tool, looked up by gard. They do not come from whatever the offer lists
  under the name, because a gard's tool shadows an account-wide one and a
  resumed process's def lists the account-wide ones first. While that
  worker is not back, the recorded pack stands in, under the current
  policy.

Where the pack matters (the policy allows by pack, or configures one), the
task names its pack (`expect_pack`). The registry hands it only to a worker
serving the tool under that pack, at first dispatch, at flush after a
reconnect and at re-dispatch after a worker dies. A worker that comes back
with the tool in another pack, allowed or not, does not get the call: it
fails closed with an error result. The key stays on the `tool_call` and
`tool_result` events.

A code-mode program's inner call reuses its seq's recorded key, gard and
result only if its name and arguments match the journal. A program that
makes a different call at a journaled seq gets an error for `run_code` and
is not resumed.

Only core's own records carry these fields. Replay reads them from `tool_call`
events with source `system`, `child_run_id` and the ask fields from
`subagent_launched`, and `wait_started_at` from `waiting_for_timer`.
`Replay.from_model/1` strips all of them from a model's calls, both fresh
calls and those read back from the logged `llm_response`. Code-mode inner
calls read the recorded key and gard from system `tool_call` events in the
journal.

A stable key prevents a repeated effect only on a worker that deduplicates
by it. A call recorded without a key is sent again without one.
