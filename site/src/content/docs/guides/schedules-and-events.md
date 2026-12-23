---
title: Schedules, events and webhooks
description: Start runs on a schedule, from an event, or from another service.
---

A **trigger** starts a run without a person. Manage triggers on the dashboard, with `nornsctl`, or through the [API](/api/triggers/).

## On a schedule

```bash
curl $NORNS_URL/api/v2/triggers \
  -H "Authorization: Bearer $NORNS_API_KEY" -H "Content-Type: application/json" \
  -d '{"subagent_id": 7, "name": "morning", "cron": "0 9 * * 1-5",
       "timezone": "America/Toronto", "message": "Summarise the new tickets."}'
```

Add `"conversation_key"` to keep one history across firings. For a single firing, use `"kind": "once"` with `"fire_at"`.

If the conversation is still busy when the time comes, that firing is skipped.

## Let the agent schedule itself

With the built-in `schedule` tool, an agent can set its own reminders: "remind me on Friday" or "check again in an hour". The reminder arrives in the same conversation.

## Events

Events let agents react to things without knowing about each other. Publish one from your code:

```bash
curl $NORNS_URL/api/v2/events \
  -H "Authorization: Bearer $NORNS_API_KEY" -H "Content-Type: application/json" \
  -d '{"event": "deploy.done", "payload": {"env": "production", "version": "1.4.2"}}'
```

Subscribe with a trigger. The message can use fields from the payload:

```json
{"subagent_id": 7, "name": "after-deploy", "kind": "event", "event": "deploy.done",
 "event_filter": {"env": "production"}, "message": "Check the site. Version {{version}} is live."}
```

If the subscriber is busy, the event waits and is tried again for up to a day.

An agent can publish too, if its `builtins` include `publish`. The event gets the Agent's name in front, such as `support.ticket_escalated`. Another Agent can only receive it with a [grant](/guides/subagents/#ask-another-agent) for the door `events`.

## Webhooks from other services

A **hook** is a URL that starts a run when something posts to it.

```bash
nornsctl hooks create --agent 7 --name github --signature github --signing-secret "$SECRET"
```

It prints the URL to give the other service. Norns can check signatures from GitHub, Stripe and Slack. Use `--message-path` to pick the part of the body that becomes the message.

For the other direction, where Norns calls you, see [Run webhooks](/guides/webhooks/).
