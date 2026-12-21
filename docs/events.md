# Events

The account's event bus. Anything can publish a named event with a JSON
payload; any subagent can subscribe with an event trigger (`kind: "event"`,
`event`, optional `event_filter`, a `message` with `{{payload.path}}`
placeholders). Fire and forget: for a question that needs an answer, use
`ask_agent`.

## Publishers

| Who | How | Name | Reaches |
|---|---|---|---|
| An outside system | `POST /api/v2/events`, MCP `publish_event` | any valid name | triggers in the key's Agents |
| Norns itself | core code (`Norns.Events.publish(..., source: "core")`) | `goal.*`, `run.*`, `agent.*`, `norns.*` | every trigger in the account |
| An Agent | the opt-in `publish` built-in | `<agent slug>.<name>` | the Agent's own triggers; another Agent's only with a grant |

An Agent owns its prefix: no one else's `publish` can produce
`steward.pr_waiting`, and no Agent can publish in core's namespaces. To let
pls react to the Steward's events, the Steward grants pls the door
`events` (Agent page, "Other agents", or `POST /api/v2/agents/steward/grants`
with `door: "events"`). That door is every Agent's without declaring it, and
asks nothing.

Core publishes today: `goal.report` (a goal's new progress report: `goal_id`,
`title`, `agent`, `agent_name`, `report`, `metric`, `url`, `run_id`).

## Delivery

Every event is written to `events`, with one `event_deliveries` row per
trigger it reaches. A delivery starts its run at once if it can. If the
subscriber's conversation is busy (a run under way, or waiting on a person),
or its Agent or goal is paused, the delivery waits and
`Norns.Events.DeliveryJob` tries again (every 30 seconds while busy, every 5
minutes while paused), for up to a day; then it is dropped. A trigger that
was disabled or deleted, or whose subagent was archived, drops its waiting
deliveries.

The `publish` call is recorded with its run and tool call id, so a run
replayed after a crash publishes once.

## Seeing it

`/events` lists the latest 100 events: name, who published it, payload, and
each delivery (delivered with its run, waiting and why, or dropped).
`GET /api/v2/events` (`?event=`, `?limit=`) and MCP `list_events` return the
same. Events are kept 30 days (hourly `RetentionJob`).
