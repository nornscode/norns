# Goals

A goal is what one subagent works toward over many runs (`Norns.Goals`).
Phase 1 of `docs/plan-long-horizon.md`.

## What a goal holds

- `title`, `target` (what done looks like), `done_when` (checks that must
  all hold)
- `metric`: optional `{name, unit, target, direction: up|down}`, and
  `metric_value`, its latest reading
- `deadline`, `budget_usd` (enforced from phase 2)
- milestones: `title`, `check`, `due_at`; `pending`, `done` (with
  `evidence` and the run that completed it) or `dropped`
- `status_note`: the short note the subagent keeps on where things stand,
  versioned (`note_version`)
- `status`: `active`, `paused`, `done`, `abandoned`, `missed`

A subagent has at most one open (active or paused) goal. Every change is a
row in `goal_entries` (`created`, `note`, `metric`, `milestone`, `status`,
`edit`), with the run and tool call that made it or the person (`by`).

## In a run

While the subagent's goal is active:

- a new run gets `goal_id`, so a goal's runs and spend are one query
- each LLM task carries `goal` (`Norns.Goals.describe/1`: target, checks,
  metric, deadline and days left, budget and spend, milestones, note). Core
  writes no prose; the worker puts it in the prompt, as it does the
  conversation summary. A worker that ignores it still works: the subagent
  can call `goal_read`
- the subagent is offered `goal_read`, `goal_update` and
  `milestone_complete`, unless its `builtins` list leaves them out

`goal_update` writes the note, a metric reading, adds or drops pending
milestones, and may mark the goal `done` once no milestone is pending.
`milestone_complete` needs evidence. Both record the run and tool call id,
so a call replayed after a crash changes nothing twice. The subagent cannot
abandon or pause its goal, move its deadline or change its budget: people
do that through the API, MCP or the dashboard.

## Over weeks

- `fresh_runs` (default true): a scheduled or event run of the subagent
  starts a new conversation (`goal-<id>-<n>`) instead of the trigger's, so
  no conversation grows for weeks. Replies still go where the run's origin
  says. People's messages are not affected.
- `budget_usd` is checked before each LLM call of a goal run, over the
  goal's whole life. The log gets a `budget` entry at 50% and 80%. At 100%
  the run fails with `budget_exceeded` and the goal pauses.
- While a goal is paused, the subagent's scheduled and event runs are
  skipped (`goal_paused`), so it does not work, or spend, without its goal.
- A goal still open at its deadline is marked `missed` by the minutely
  scheduler.

## API

    GET   /api/v2/agents/:agent/goals              ?status=
    POST  /api/v2/agents/:agent/goals              {subagent, title, target, ...}
    GET   /api/v2/agents/:agent/goals/:id
    PATCH /api/v2/agents/:agent/goals/:id          fields, status, add_milestones, drop_milestones
    GET   /api/v2/agents/:agent/goals/:id/entries

MCP: `list_goals`, `get_goal`, `get_goal_entries`, `create_goal`,
`update_goal`. Dashboard: Goals on the Agent page, and
`/agents/:agent/goals/:id`.
