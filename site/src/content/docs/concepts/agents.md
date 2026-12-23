---
title: Agents and subagents
description: What an Agent is, what a subagent is, and how they relate.
---

An **Agent** is what people talk to: a support assistant, a research bot. It has its own runs, costs, keys and schedules, and it can't see other Agents.

A **subagent** is one worker inside it: a name, a model, a prompt and a set of tools. Simple Agents have one. Larger ones have a few, and they can launch each other.

:::note
In the SDKs, the `Agent` class describes a subagent. The Agent it belongs to is a slug such as `support`. If you don't name one, Norns uses the `default` Agent.
:::

## Defining an Agent

Keep the definition in your code. A worker sends it when it starts:

```python
from norns import Agent, Norns

triage = Agent(name="triage", model="claude-sonnet-5", system_prompt="Sort new tickets.")
writer = Agent(name="writer", model="claude-sonnet-5", system_prompt="Draft replies.")

Norns("http://localhost:4000", api_key="nrn_...").run([triage, writer], realm="support")
```

`realm` is the Agent's slug. Each change is saved as a new version, and a subagent you remove from the code is archived. Its runs are kept.

## Keeping Agents apart

Give each product its own Agent. A key can cover one Agent, some of them, or all. A worker only takes tasks for the Agents its key covers.
