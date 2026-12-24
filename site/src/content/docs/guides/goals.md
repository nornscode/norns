---
title: Goals
description: Give a subagent something to work toward over weeks or months.
---

A **goal** is what a subagent works toward over many runs. It holds a target, a metric, milestones, a budget and a status note that the subagent keeps up to date.

```bash
curl $NORNS_URL/api/v2/agents/support/goals \
  -H "Authorization: Bearer $NORNS_API_KEY" -H "Content-Type: application/json" \
  -d '{
    "subagent": "triage",
    "title": "Clear the ticket backlog",
    "target": "No ticket older than 7 days.",
    "metric": {"name": "old tickets", "target": 0, "direction": "down", "start": 140},
    "deadline": "2027-03-31T00:00:00Z",
    "budget_usd": 100,
    "milestones": [{"title": "Under 50", "check": "old tickets < 50"}]
  }'
```

While the goal is active, every run of the subagent sees it. Add a [schedule](/guides/schedules-and-events/) so it works on the goal without being asked.

A subagent has one open goal at a time.

## What the subagent can change

It can update the note and the metric, add milestones, and complete them with evidence. It can mark the goal done when no milestone is left. Only people can change the deadline or budget, pause the goal or abandon it.

## Checks

- **A checker.** Name another subagent as `checker` and it judges the evidence for each milestone.
- **Your approval.** Set `needs_approval` on a milestone and it waits for you.
- **A review.** Set `review_cron` and the subagent writes a regular review.

## Budget

`budget_usd` covers the whole goal, including runs it launched. At the limit, the goal pauses.

## Public page

Set `public` to `true` to get a read-only page you can share. It shows progress, spend and milestones. Tool inputs and results stay hidden unless you list the tool in `public_tools`.

See the [goal endpoints](/api/goals/).
