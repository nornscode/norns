# Long-horizon agents

An agent that works toward one goal for days or weeks: grow an account,
watch a production line until yield recovers, clear a backlog. Norns
already keeps the log, waits, schedules, asks people and caps spend. What it
lacked is the layer that keeps one agent pointed at one goal across many
runs.

Published long runs agree on what that layer is (OpenAI's 25-hour Codex
run, Anthropic's long-running harness): a target with a "done when" test,
a plan of milestones with a check each, a short status file the agent keeps
current, and a check before claiming progress. A weeks-long agent mostly
waits, so the rest is runtime work: runs that start fresh instead of one
conversation that grows forever, and a budget for the whole goal.

## Phases

Each phase is its own PR, in order.

1. **Goals** (`docs/goals.md`). A goal per subagent: target, `done_when`,
   metric, deadline, budget, milestones, status note, and a log of every
   change. Built-ins `goal_read`, `goal_update`, `milestone_complete`,
   offered only while the subagent has an active goal. The goal rides in
   each LLM task (`goal`) and the worker puts it in the prompt. Runs carry
   `goal_id`. API under `/api/v2/agents/:agent/goals`, MCP tools, a Goals
   section on the Agent page and a goal page.
2. **Weeks-long runs.** Fresh-start option on a goal: each scheduled run
   starts a new conversation and carries only the goal and its note. The
   goal's budget is checked before each LLM call; over it, the goal pauses.
   A goal past its deadline is marked `missed`.
3. **Checks and check-ins.** A checker subagent per goal:
   `milestone_complete` hands it the evidence and only a pass marks the
   milestone done. Milestones that need a person's approval park on
   `ask_human`. A review schedule on the goal (e.g. weekly) asks the
   subagent for a digest.
4. **Public goal page.** Opt-in, read-only: metric over time, milestones,
   notes, runs and tool calls. Tool output hidden unless the tool is listed
   in the goal's `public_tools`.
5. **The test run.** A GoodHype Agent spends 30 days trying to grow a new,
   labeled X account to a follower target, with a public page. Python SDK
   support for goals first.
6. **After the run.** A simulated clock to test long runs in minutes; evals
   over whole goals; goals in the TypeScript and Elixir SDKs; durable file
   storage if the run needs it. Chosen from what the run teaches.
