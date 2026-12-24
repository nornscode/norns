# Connections

## Status: core shipped 2026-12 (Slack first). Design: [channel connections directory](https://claude.ai/artifact/NS2e9KpavoyzSSXLfBZEQT).

Every agent that talked on a messaging service built its own bridge: a
listener kept open, a conversation key per chat, `send_message`, waiting for
the run, posting the reply, relaying `ask_human`, holding messages while the
conversation was busy. Mimir did it for Slack, GoodHype for X DMs, Fulla and
pls for Telegram, Signal and SMS. Adding a second agent to the same service
meant doing it again.

A **connection** is one identity on a service (a Slack workspace install, a
Telegram bot, a phone number), set up once for the Account. An Agent routes
its messages by naming it in a channel of its definition. Norns starts the
runs and sends the replies; a **gateway** worker holds the listener.

## The pieces

| Piece | Where | What it is |
| --- | --- | --- |
| Connector | gateway (SDK) | Code that speaks one service: listen, send. |
| Connection | core, `connections` | One identity: connector, config, encrypted secrets, status. |
| Binding | Agent definition | A channel with a `connection`: which messages reach which subagent. |
| Gateway | any worker | Joins with `connectors`; holds the connections it may. |

## Creating a connection

Dashboard: Infrastructure → Connections → pick a service → Connect.
API:

```
POST /api/v2/connections
{"name": "deeptree-slack", "connector": "slack",
 "secrets": {"bot_token": "xoxb-...", "app_token": "xapp-..."}}
```

Secrets are encrypted at rest (AES-256-GCM, key from `NORNS_VAULT_KEY`,
else derived from `SECRET_KEY_BASE`; changing it makes stored secrets
unreadable) and never returned: responses list `secrets_set`. A `PATCH`
with `secrets` sets the ones given and keeps the rest; an empty string
removes one. `agent` keeps a connection to one Agent; without it any Agent
of the Account may bind it. A `PATCH` with `agent` changes that (`""`
opens it to any Agent, which takes a key over every Agent), and a gateway
that may now hold it picks it up at once.

## Binding it in an Agent

```json
"channels": [
  {"name": "slack", "connection": "deeptree-slack", "subagent": "mimir-agent",
   "match": {"mention": true}},
  {"name": "slack-dm", "connection": "deeptree-slack", "subagent": "pls",
   "match": {"dm": true, "senders": ["U0456"]}}
]
```

`match` takes `dm` (true/false), `mention` (true: mentioned, or a DM),
`chats` (ids or names like `#eng`) and `senders` (ids). With none, every
message matches. When channels of several Agents match, the one with the
most rules wins, then the lower Agent id, then the channel name.
`conversation` is `thread` (default: chat plus thread when the connector
gives one), `chat`, or `sender`. A push naming a connection that doesn't
exist, or one kept to another Agent, is refused.

### Routes on the dashboard

A connection's page can add the same thing without a code push: "Send
messages to" picks a live subagent of an Agent that may use the connection,
plus which messages (mentions and DMs, DMs only, everything but DMs, every
message) and optional chats and senders. These are rows in
`connection_routes`, outside any definition, so a push neither needs nor
removes them; removing the subagent (archive) makes the route match
nothing. The API is `POST /api/v2/connections/:id/routes` (`agent`,
`subagent`, `match`, `conversation`) and `DELETE
/api/v2/connections/:id/routes/:route_id`. Routes and definition channels
compete on equal terms in the ordering above.

## Inbound

The gateway sends `connection_inbound` with one message:

```json
{"id": "1700000000.000100", "chat": "C0123", "chat_name": "#eng",
 "thread": "1700000000.000100", "dm": false, "mentioned": true,
 "sender": {"id": "U0456", "name": "Anson"}, "text": "what broke last night?"}
```

An email also carries `subject`, and its heading line reads `[Email via
support, from Dana <dana@example.com>, subject: Invoice]`.

Where a chat message is the wrong shape for the service, a second line says
how the answer should read: `[Write your answer as an email: a greeting, …]`.
Email and SMS have one; the chat services have none. A connection's `style`
config replaces its connector's. A run started by a trigger with `post_to`
gets the same note after its message, since no message came in to carry it.

Core drops a redelivered `id`, finds the binding, and sends the text to the
subagent in conversation `<connection>:<chat>[:<thread>]`. The text starts
with a line naming where it came from, `[Slack via deeptree-slack, in #eng]`
(`in a DM` for a DM), and outside a DM the sender's name goes before it. A conversation parked on
`ask_human` takes it as the answer; one mid-run takes it as an
interjection; otherwise it starts a run with `trigger_type: "channel"` and
origin `{"kind": "channel", "source", "connection", "channel", "sender",
"address"}`. A message no binding matches is kept as `unrouted`; one the
conversation can't take yet is `queued` and routed when its run ends.

## Outbound

For a run whose origin is a channel, core pushes `connection_deliver` to
the gateway holding the connection:

```json
{"message_id": 812, "connection_id": 3, "kind": "reply",
 "address": {"chat": "C0123", "thread": "1700000000.000100", ...},
 "text": "Nothing broke.", "run_id": 4411}
```

`kind` is `question` (the run parked on `ask_human`), `reply` (it
completed) or `failed` (a short apology; nothing for a cancel). The gateway
answers `connection_sent` with `{"connection_id", "message_id", "ok",
"detail"}`. A message made while no gateway holds the connection stays
`pending` and is pushed when one claims it (up to a day later).

A trigger can post too. Create or update it with `"post_to": {"connection":
"team-slack", "chat": "C0123"}` and each run it starts answers in that chat
(top level, no thread), the way a channel run does. The connection must be
kept to the trigger's Agent or open to every Agent; `"post_to": null` stops
it.

## Feedback

The gateway reports the service's id for each message it posted, as
`external_id` in `connection_sent`. When someone reacts to or edits one of
those messages, it sends `connection_feedback`:

```json
{"connection_id": 3,
 "feedback": {"message": "1700000000.000200", "kind": "reaction",
              "reaction": "-1", "sender": {"id": "U0456", "name": "Anson"}}}
```

Core records it as an outcome (`docs/outcomes.md`) on the run that sent the
message: approving reactions as `positive` (score 1), disapproving ones as
`negative` (score -1), any other reaction as `reaction`, and an edit
(`"kind": "edit"`, `"text"`) as `edited`. A redelivery is not recorded
twice. Removing a reaction is not reported.

## Gateways

A worker joins `worker:lobby` with `"connectors": ["slack"]` (or maps with
`name`, `title`, `summary`, `needs`, `secrets`, `config` for its own
connectors, which then appear in the directory). It may hold a connection
when the connection is enabled, its connector is served, and the
connection's scope is within the worker's agents (an unscoped connection
needs `"agents": "all"`). When no gateway holds a connection, its page
says why: nothing serves the connector, or the gateways that do have keys
that don't cover it. One gateway holds a connection at a time; the
others take over when it leaves. Holding one, the gateway gets
`connection_start` (`id`, `name`, `connector`, `config`, `secrets`) and,
when the connection changes or is removed, `connection_stop` followed by a
fresh `connection_start` if it still may hold it. It reports
`connection_status` (`listening` or `error`, `detail`, `identity`).

## Hosted connections

The app Norns runs in can hold connections itself, so no worker gateway
is needed: Norns Cloud hosts Slack over its Events API. It names a module
implementing `Norns.Connections.Host` in `config :norns,
:connection_host` (title, connectors it hosts, their secrets, setup steps
for the page). A connection created with `"hosted": true` is never
claimed by a worker gateway; the host claims it and does a gateway's job
in-process (`Gateways.claim/2`, `Router.inbound/2`,
`{:connection_deliver, payload}`, `Outbound.delivered/4`, `set_status/2`),
hearing every account's changes on `Connections.changes_topic/0`. A
self-hosted Norns has no host, and `hosted` is refused.

Hosted email (Norns Cloud) gives a connection its own address. `config`
takes `address` (the part before the @; made from the name if empty) and
`allow` (who may write to it: addresses, `@domains`, or `*`; the
account's members if empty). The host only
hands core mail whose sender it verified and `allow` covers; anything else
is refused before it reaches a subagent. The chat is the sender's address
and the thread is the email thread, so each thread is a conversation. A
trigger's `post_to` takes an email address as its `chat`.

## Not yet

- Norns Cloud's own Slack app (Add to Slack).
- Forward mode: hand the event to the Agent's own worker instead of
  routing (for pls's richer channel).
- A `send_to` built-in for messages the agent starts itself.
- Buttons for `ask_human` choices; typing indicators.
