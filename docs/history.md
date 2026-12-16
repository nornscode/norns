# History: memory as search over the run log

Norns keeps every run's log forever (`run_events`). A subagent remembers by
searching that log, the way a coding agent greps a repo, instead of through
a memory store that something has to decide what to write into. Three
built-ins, from cheap to general:

| Tool | What it does |
|---|---|
| `history_describe` | Subagents, run counts, date range, conversations, event types, and the query views. |
| `history_search` | Full-text search (Postgres `websearch_to_tsquery`) over user messages, model replies, tool calls and results, outputs, errors, and questions and answers. Filters: subagent, conversation, run, event type, time. Hits carry run id, sequence and a highlighted snippet. |
| `history_query` | Structured queries as JSON, not SQL: `from` events or runs, `where` filters, `group_by` with counts, `order`, `limit`. Answers counts and timelines ("every failed `send_email` this week, per day") and reads a run's events in order. |

## Scope

Every read is limited to the caller's account and Agent: a subagent sees the
runs of all subagents in its own Agent and nothing else. Per-person scoping
(when an Agent serves several people) is not built; `Norns.History.scoped_runs/2` is where
it would go. Encrypted content (`$enc` blocks) is opaque to
core, so it is neither indexed nor matched. The history tools' own calls and
results are left out of the index so a search never finds earlier searches.
The tools answer to `allow_inspect_runs` in the subagent policy, like
`inspect_run`. (`history_query` with `from: "runs"` replaced the old
`list_runs` built-in.)

## Search

`norns_event_text(event_type, payload)` (SQL, immutable) is the plaintext of
an event; a GIN expression index covers it, plus one on a run's opening
message (`runs.input->>'user_message'`).

## Outcomes

Outcomes on runs (`docs/outcomes.md`) are in the history too. Search
matches an outcome's label and note, and every hit carries its run's newest
outcome. `history_query` filters and groups by `outcome` (on runs, the
newest one's label, or `any` / `none`), and orders runs `best` or `worst`
by outcome score, so an agent can look up which past attempts worked.

## Why JSON and not SQL

Raw SQL would be the more general tool, and models know it well. It would
also need Postgres itself to enforce the Agent boundary: a separate
read-only login that can see only token-scoped views. That design was built
and passed CI (first commit of norns PR 120), then set aside for now. The JSON form
can only ask for the fields and filters `Norns.History.Query` names, and it
scopes through the same base query as search, so it needs no extra login and
no views to keep stable. If agents keep running into its limits (joins,
"X happened, then Y failed", fields inside payloads), that is the signal to
add SQL.
