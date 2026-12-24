---
title: Credentials
description: Let tools use a secret without holding it, and let people sign in with their own accounts.
---

By default, secrets live in your worker's environment and Norns never sees them. If you would rather not put a secret on a worker, Norns can keep it.

## How it works

1. You save a **credential**: a secret, and the hosts it may be sent to.
2. Each tool call gets a short-lived stand-in for it.
3. The tool sends its request through the Norns gateway, which swaps in the real secret.

The stand-in expires with the tool call and works only for those hosts.

## Use one

Add it on the dashboard under **Credentials**, then name it on the subagent:

```python
import httpx
import norns
from norns import Agent

@norns.tool
def open_issue(repo: str, title: str) -> str:
    """Open a GitHub issue."""
    response = httpx.post(
        norns.gateway_url("api.github.com", f"/repos/{repo}/issues"),
        headers={"Authorization": f"Bearer {norns.credential('github')}"},
        json={"title": title},
    )
    return response.text

coder = Agent(name="coder", tools=[open_issue], credentials=["github"])
```

Every use is written to the run's log. The helpers are in the Python SDK only for now.

## People's own accounts

An agent that several people use should read each person's own calendar, not one shared account.

1. Register an OAuth app under **Credentials** (Google, Microsoft, Dropbox, GitHub or your own).
2. Create a credential that uses it.
3. Declare it on the tool: `@norns.tool(credentials=["google"])`.

The first time someone needs the tool, the agent sends them a sign-in link and waits. After that, the tool uses the token of whoever the run is for. Tokens never reach the worker.

See the [credential endpoints](/api/credentials/).
