---
title: Runs
description: What a run is, its statuses, and its event log.
---

A **run** is one piece of work, from a message to a final answer. It can take a second or several months.

| Status | Meaning |
| --- | --- |
| `pending` | Accepted, not started yet. |
| `running` | Working. |
| `waiting` | Stopped until a person answers a question. |
| `completed` | Finished, with an `output`. |
| `failed` | Stopped by an error or a cancel. |
| `superseded` | A newer message took over. |

## The event log

Everything a run does is an event: each model answer, tool call, tool result and wait. The dashboard shows the log, and so does the [API](/api/runs/). Norns rebuilds a run from this log after a restart.

## What starts a run

- A message from your code.
- A [schedule, an event or an inbound webhook](/guides/schedules-and-events/).
- A message in [Slack or another service](/guides/connections/).
- [Another subagent](/guides/subagents/).

Each run records what started it and who it acts for.

## Retry, fork, cancel

- **Retry** starts a failed run again.
- **Fork** starts a new run from an earlier step, with a different message if you like.
- **Cancel** stops a run. A cancelled run is `failed` with the error code `cancelled`.

All three are on the run's page and in the [API](/api/runs/).
