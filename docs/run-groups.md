# Run groups

A run group is a set of runs in one Agent that can be listed, capped and
cancelled together. It is a primitive for services built on Norns: a batch
job, an import, a swarm board. Norns enforces the cap and the cancel; the
service decides which runs to start, retry or wait for.

## API

```
GET   /api/v2/agents/:agent/groups             ?status=open|closed|over_budget|cancelled
POST  /api/v2/agents/:agent/groups             {name, budget_usd, metadata}
GET   /api/v2/agents/:agent/groups/:id         the group, its spend and its runs by status
PATCH /api/v2/agents/:agent/groups/:id         {name, budget_usd, metadata}
GET   /api/v2/agents/:agent/groups/:id/runs    ?status=, ?limit=
POST  /api/v2/agents/:agent/groups/:id/close   no new runs; runs under way finish
POST  /api/v2/agents/:agent/groups/:id/cancel  no new runs; runs under way are cancelled
```

A run joins a group when its message names it:

```
POST /api/v2/subagents/:id/messages  {"content": "...", "group_id": 12}
```

The group must be in the subagent's Agent (422 otherwise). A group that is
not `open` refuses with 409 `group_closed`. A child launched by a run in a
group (`launch_agent`) joins the same group, so the cap and cancel cover the
whole tree.

Runs carry `group_id` in the API, in `GET /api/v2/runs?group_id=`, and in run
webhook bodies, so a service can follow its runs with `run.completed` and
`run.failed` webhooks.

## Statuses

| Status | New runs | Runs under way |
| --- | --- | --- |
| `open` | accepted | run |
| `closed` | refused | finish |
| `over_budget` | refused | fail at their next LLM call |
| `cancelled` | refused | cancelled |

## Budget

`budget_usd` is a ceiling over the group's whole life, summed from the usage
on its runs' `llm_response` and `context_compacted` events and priced as the
costs page prices them. It is checked before every LLM call of every run in
the group. At or over it, the run fails with `budget_exceeded` (details carry
`group_id`, `budget_usd`, `spent_usd`) and the group becomes `over_budget`.
The Agent is not paused. Raising the budget with `PATCH` reopens the group.

Agent caps (`Norns.Agents.Control`) and goal budgets still apply to runs in a
group; whichever is reached first stops the run.
