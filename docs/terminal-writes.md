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

- if the row is still active, writes the row (and, unless superseded, the
  conversation from the replayed history) with `end_run(run, nil, ...)`,
  enqueues the child notice, broadcasts the end once, and goes idle;
- if the row already ended, goes idle and announces nothing.

It sends nothing to the model or a worker. Running it twice gives the same
log, row and conversation. A cancel of a run whose log has already ended
returns `{:error, :finished}` and resumes the run, so this path settles it.

## What this does not own

Recovery and input policy own which run is active in a conversation
(guarantee 2) and the order of the steer transition: the successor run is
created, then the old run is marked superseded. `end_run` makes the
supersede write atomic and refuses it if the old run already ended. It does
not choose the order or enforce one active run per conversation.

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
- tool policy judges the call by the pack the catalog reports or, while no
  worker serves the tool, the recorded pack, under the current policy. The
  pack's settings go with the call.

Only core's own records carry these fields. Replay reads them from `tool_call`
events with source `system`, `child_run_id` and the ask fields from
`subagent_launched`, and `wait_started_at` from `waiting_for_timer`.
`Replay.from_model/1` strips all of them from a model's calls, both fresh
calls and those read back from the logged `llm_response`. Code-mode inner
calls read the recorded key and gard from system `tool_call` events in the
journal.

A stable key prevents a repeated effect only on a worker that deduplicates
by it. A call recorded without a key is sent again without one.
