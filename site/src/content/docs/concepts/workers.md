---
title: Workers
description: What a worker does, how to run several, and how to stop one safely.
---

A **worker** is a process you run. It connects out to Norns, so it needs no open port. It does two jobs: it calls the model, and it runs your tools.

## More than one

Start as many as you like. Norns shares tasks between workers that have the tool a call needs. If none is connected, tasks wait for one.

Workers can differ. One can serve model calls while another serves only tools that need a certain machine. Give a tools-only worker `capabilities=["tools"]`.

## Stopping

On SIGTERM a worker finishes the tasks it holds, then leaves. It has 30 seconds by default, or `NORNS_SHUTDOWN_TIMEOUT`. New work waits for the next worker, so a deploy loses nothing.

If a worker dies instead, Norns gives its tasks to another one. A task is tried three times before the agent is told it failed.

## Worker IDs

Set `NORNS_WORKER_ID` to keep a worker's name the same across restarts. The worker uses it to remember which [side effects](/concepts/tools/#side-effects) it already did.

## Serverless workers

A worker can sleep until it is needed. You register its tools and a wake URL, and Norns sends a signed request to that URL when a task arrives.

1. [Declare it](/api/workers/) with `POST /api/v2/serverless_workers`. Keep the `secret` in the response, because it is shown once.
2. When the wake arrives, check the `X-Norns-Signature` header. It uses the [same scheme](/guides/webhooks/#check-the-signature) as run webhooks.
3. Connect as a worker with the same `worker_id` and serve tasks.
4. Disconnect when idle, and only then answer the request with `200`. Most platforms stop an instance once it has answered.
