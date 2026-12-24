---
title: Connections
description: Put an agent in Slack or another messaging service.
---

A **connection** is one identity on a messaging service, such as a Slack workspace or a phone number. Norns starts a run for each message, and sends the answer and any questions back.

## Set one up

1. On the dashboard, open **Connections**, pick a service and follow its steps. Tokens are encrypted and never shown again.
2. Run a gateway, which is a worker that listens to the service:

```python
from norns import Norns
from norns.connectors.slack import SlackConnector  # pip install 'norns-sdk[slack]'

Norns("http://localhost:4000", api_key="nrn_...").run_gateway([SlackConnector()])
```

3. Say which messages go to which subagent. Use **Send messages to** on the connection's page, or put it in your code:

```python
norns.run(
    [support],
    realm="support",
    channels=[{
        "name": "slack",
        "connection": "acme-slack",
        "subagent": "support",
        "match": {"mention": True, "chats": ["#help"]},
    }],
)
```

`match` can use `dm`, `mention`, `chats` and `senders`. Without it, every message matches. If several routes match, the one with the most rules wins.

## Conversations

Each thread is its own conversation. Set `conversation` to `chat` for one per channel, or `sender` for one per person.

## Post from a schedule

Add `post_to` to a trigger and its answer goes to that chat:

```json
{"post_to": {"connection": "acme-slack", "chat": "C0123"}}
```

## Reactions

A thumbs-up or thumbs-down on a reply is recorded as an [outcome](/guides/history/#outcomes) of the run that sent it.
