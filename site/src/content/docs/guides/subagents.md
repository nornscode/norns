---
title: Several agents
description: Launch subagents, group their runs, and ask another Agent.
---

## Launch a subagent

A subagent can hand work to another one in the same Agent with the built-in `launch_agent` tool. The parent waits for the result, or carries on and gets it later as a message.

```python
from norns import Agent

explorer = Agent(
    name="explorer",
    model="claude-haiku-4-5",
    system_prompt="Find the relevant files. Don't change anything.",
    subagents={"mode": "disabled"},
)
lead = Agent(
    name="lead",
    model="claude-sonnet-5",
    system_prompt="Plan the change. Use explorer to look around.",
    subagents={"mode": "allowlist", "allowed_agents": ["explorer"], "max_depth": 1},
)
```

By default a subagent may launch any other in its Agent. Set `subagents` to limit that. After a crash, the parent reattaches to the child that is already running.

## Group runs

A **run group** lets you list, cap and cancel many runs together, such as a batch import.

```bash
curl $NORNS_URL/api/v2/agents/support/groups \
  -H "Authorization: Bearer $NORNS_API_KEY" -H "Content-Type: application/json" \
  -d '{"name": "nightly import", "budget_usd": 25}'
```

Send messages with the group's ID as `group_id`. Runs that those runs launch join the group too. At the budget, the group stops taking new runs, and runs under way fail at their next model call. Raising the budget reopens it.

See the [run group endpoints](/api/run-groups/).

## Ask another Agent

Agents can't see each other. One can ask another only if the other allows it:

1. The Agent being asked declares a **door**: a name, and the subagent that answers there.
2. It grants the asking Agent access to that door.
3. The asking subagent lists `ask_agent` in its `builtins`.

```python
# In the calendar Agent's worker
norns.run([calendar], realm="calendar", doors={"bookings": "calendar"})

# Once, with a key that covers the calendar Agent
client.grant("calendar", "support", door="bookings")
```

The asking run waits for the answer, for up to four hours unless it sets another deadline.
