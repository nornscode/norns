# Goals

A goal is what one subagent works toward over many runs (`Norns.Goals`).
Phase 1 of `docs/plan-long-horizon.md`.

## What a goal holds

- `title`, `target` (what done looks like), `done_when` (checks that must
  all hold)
- `metric`: optional `{name, unit, target, direction: up|down, start,
  hold_days}`, and `metric_value`, its latest reading. `start` is where the
  number stood when the goal began: the chart draws it as the first point,
  and the goal shows how far it has come from there toward the target.
  `hold_days` is for a goal that must stay at its target for that many days
  in a row (inbox zero 15 days running): once a day ends at the target, the
  goal shows "day 3 of 15" and a row of day squares instead of the
  countdown. Core counts the days from the readings (last reading of each
  day in the review time zone), not from anything the subagent says.
  `kind` names the goal's shape, which decides how the dashboard shows it:
  `reach` (get a number up to the target), `reduce` (bring a count down to
  it), `hold` (reach it, then keep it `hold_days` days in a row), `within`
  (stay inside the target as a limit day after day: "12 of 14 days
  within") or `rate` (the target per `period`, `week` or `month`, each
  reading being the period's count so far: "3 of 5 this week"). Left out,
  it is `hold` with `hold_days`, `reduce` when the direction is down, else
  `reach`. Reach, reduce and hold goals with a deadline get a pace line, a
  straight line from where they started to the target by the deadline (by
  the last day a full run can start, for hold), and show "on pace", "N
  behind pace" or "N ahead of pace". A goal running past 90 days charts one
  point a week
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

`goal_update` also takes a `report`: a few plain lines for people (what got
done, what waits on them, what is blocked). The goal page shows the latest
one at the top. Each new report publishes the `goal.report` event (`docs/events.md`; payload:
`goal_id`, `title`, `agent`, `agent_name`, `report`, `metric`, `url`,
`run_id`), so an event trigger on another Agent in the account, such as a
personal assistant, can pass it on to the owner. `event_filter` on `agent`
narrows it to one Agent's goals.

## Over weeks

- `fresh_runs` (default true): a scheduled or event run of the subagent
  starts a new conversation (`goal-<id>-<n>`) instead of the trigger's, so
  no conversation grows for weeks. Replies still go where the run's origin
  says. People's messages are not affected.
- `rollover_at` (default 30,000; 0 is never): when any run of the subagent
  starts and the conversation's last call carried this many input tokens
  (the whole prompt, as the provider counted it; a guess from the messages
  when there is no count yet) or more, it starts over: the goal and its status note carry the state, plus
  the last few messages from a user turn. The run log gets
  `context_rolled_over`; older turns stay searchable with the history
  tools. This is what keeps a standing thread (`fresh_runs: false`) cheap:
  without it, every step of every run re-reads weeks of history.
- `budget_usd` is checked before each LLM call of a goal run, over the
  goal's whole life. The log gets a `budget` entry at 50% and 80%. At 100%
  the run fails with `budget_exceeded` and the goal pauses.
- While a goal is paused, the subagent's scheduled and event runs are
  skipped (`goal_paused`), so it does not work, or spend, without its goal.
- A goal still open at its deadline is marked `missed` by the minutely
  scheduler.

## A lead and a team

A goal that splits into many independent pieces runs as a lead and workers.
The goal's subagent is the lead: it plans, and launches a worker per piece
with `launch_agent` and `wait: false`. That call answers at once ("Started
fixer as run 812"), so the lead can start ten workers and end its run. When
a worker's run completes or fails, its result comes back to the lead's
conversation as a message (`Norns.Subagents.ChildNotice`, trigger type
`child`): it starts a new lead run if the lead is idle, joins the run under
way if it is working, and waits while the lead is parked on a person. A
child's run works on its parent's goal, so the whole team's spend counts
against the goal's budget and shows on the goal page.

Give the lead `fresh_runs: false` and a `context_policy` with compaction so
its conversation is the goal's ongoing thread: workers' results, the weekly
review and the person's replies all land there. Compaction keeps a long
run small; `rollover_at` keeps the thread from growing across runs, so the
status note must hold everything the lead needs.

## Checks and check-ins

- `checker`: a subagent of the same Agent that judges milestones. With one,
  `milestone_complete` puts the milestone in `checking` and starts a run of
  the checker (origin `goal_check`) with the milestone, its check and the
  evidence. The checker is offered `milestone_verdict` (milestone, pass,
  reason). A pass makes it `done`; a fail sends it back to `pending` with
  the reason in `check_result`, which the working subagent sees in its goal.
- `needs_approval` on a milestone: after it passes (or straight away, with
  no checker) it is `awaiting_approval` until a person approves it or sends
  it back (`POST .../milestones/:milestone_id/decide`, the goal page, or
  the `decide_milestone` MCP tool).
- `review_cron` + `review_timezone`: an ordinary schedule trigger on the
  goal's subagent asks it to review the goal; it writes the review with
  `goal_update`'s `review`, kept as a `review` entry and shown on the goal
  page. The trigger is disabled while the goal is not active and removed
  with `review_cron`.
- The subagent can mark its goal `done` only with no milestone pending,
  being checked or awaiting approval.

## Public page

A goal can have a read-only page that anyone with its link can open, at
`/g/<token>`. It is off by default. `"public": true` (API, MCP, or "make a
public page" on the goal page) makes a random token; `false` removes it,
and the old link stops working. Turning it on again makes a new link.

The page shows the title, target, metric chart, spend against budget,
progress report, latest review and milestones. The status note and the
log are the subagent's own notes, so they sit closed at the bottom, here
and on the dashboard's goal page; the log leaves out who made each
change. Each run of the goal opens at `/g/<token>/runs/<id>`, showing
the model's text and the tools it called. Tool arguments and results
show only for the goal built-ins and the tools named in `public_tools`;
other calls show the tool name alone. A run's input shows only for
scheduled and event runs, never a person's message.

A hosted deployment that puts the dashboard behind a sign-in has to let
`/g/` through.

## API

    GET   /api/v2/agents/:agent/goals              ?status=
    POST  /api/v2/agents/:agent/goals              {subagent, title, target, ...}
    GET   /api/v2/agents/:agent/goals/:id
    PATCH /api/v2/agents/:agent/goals/:id          fields, status, checker, review_cron, public, public_tools, add_milestones, drop_milestones
    GET   /api/v2/agents/:agent/goals/:id/entries
    POST  /api/v2/agents/:agent/goals/:id/milestones/:milestone_id/decide  {approve, note}

MCP: `list_goals`, `get_goal`, `get_goal_entries`, `create_goal`,
`update_goal`, `decide_milestone`. Dashboard: Goals on the Agent page, and
`/agents/:agent/goals/:id`.
