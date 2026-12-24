---
title: Python
description: Install the Python SDK, run a worker, and send messages.
---

```bash
pip install norns-sdk
```

Needs Python 3.11 or later. [Source](https://github.com/nornscode/norns-sdk-python) and [PyPI](https://pypi.org/project/norns-sdk/).

## Worker

```python
import os
from norns import Agent, Norns, tool

@tool
def lookup_order(order_id: str) -> str:
    """Look up an order by its ID."""
    return "Shipped yesterday"

agent = Agent(
    name="support-bot",
    model="claude-sonnet-5",
    system_prompt="You help customers with their orders.",
    tools=[lookup_order],
)

norns = Norns(os.environ["NORNS_URL"], api_key=os.environ["NORNS_API_KEY"])
norns.run(agent)
```

`run` blocks until the process is stopped. Model calls go through [LiteLLM](https://github.com/BerriAI/litellm), which reads the provider's own variable, such as `ANTHROPIC_API_KEY`. For another provider, use its prefix: `"openai/gpt-4o"`.

## Client

```python
import os
from norns import NornsClient

client = NornsClient(os.environ["NORNS_URL"], api_key=os.environ["NORNS_API_KEY"])

result = client.send_message("support-bot", "Where is order 42?", wait=True, timeout=60)
print(result.output)

for event in client.stream("support-bot", "And order 43?"):
    print(event.type, event.data)
```

Without `wait=True`, `send_message` returns as soon as the run is accepted.

## Agent options

| Option | |
| --- | --- |
| `max_steps` | How many model calls a run may make. |
| `context_window` | How many recent messages the model sees. |
| `max_tokens` | The most one answer may use. |
| `on_failure` | `"stop"` or `"retry_last_step"`. |
| `input_policy` | What a [second message](/concepts/conversations/#messages-that-overlap) does. |
| `allowed_tools`, `packs`, `builtins` | [Which tools](/concepts/tools/#which-tools-an-agent-gets) it gets. |
| `subagents` | [Which subagents](/guides/subagents/) it may launch. |

The [API reference](/api/) names the client method for each endpoint.
