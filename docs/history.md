# History: memory as search over the run log

Norns keeps every run's log forever (`run_events`). A subagent remembers by
searching that log, the way a coding agent greps a repo, instead of through
a memory store that something has to decide what to write into. Three
built-ins, from cheap to general:

| Tool | What it does |
|---|---|
| `history_describe` | Subagents, run counts, date range, conversations, event types, and the query views. |
| `history_search` | Full-text search (Postgres `websearch_to_tsquery`) over user messages, model replies, tool calls and results, outputs, errors, and questions and answers. Filters: subagent, conversation, run, event type, time. Hits carry run id, sequence and a highlighted snippet. |
| `history_query` | One read-only SELECT over views `runs`, `events`, `conversations`, `subagents`. 5 s timeout, 100 rows. |

## Scope

Every read is limited to the caller's account and Agent: a subagent sees the
runs of all subagents in its own Agent and nothing else. Per-person scoping
(when an Agent serves several people) is not built; the views and the grant
row are where it would go. Encrypted content (`$enc` blocks) is opaque to
core, so it is neither indexed nor matched. The history tools' own calls and
results are left out of the index so a search never finds earlier searches.
The tools answer to `allow_inspect_runs` in the subagent policy, like
`list_runs` and `inspect_run`.

## Search

`norns_event_text(event_type, payload)` (SQL, immutable) is the plaintext of
an event; a GIN expression index covers it, plus one on a run's opening
message (`runs.input->>'user_message'`).

## SQL safety

Postgres enforces the boundary, not a query checker:

- `history_query` runs on its own pool, logged in as a role whose only
  grants are SELECT on the `history` views. It can read no table.
- Each view filters through `history.in_scope/2`, which looks up a grant in
  `history.grants` by a token the connection sets for that transaction.
  Core writes the grant (account, Agent ids, 60 s expiry) under a random
  token before the query and deletes it after. The reader cannot read the
  grants table, so it cannot learn another query's token; forging one finds
  nothing.
- Views are `security_barrier`, the transaction is `READ ONLY`, the SQL is
  wrapped as one subquery (so no second statement and no data-modifying
  `WITH`), and there is a statement timeout and row and cell caps.

## Turning on `history_query`

The migration creates `norns_history_reader` (NOLOGIN) and its grants when
the migrating user has CREATEROLE. Then create a login and point Norns at it:

```sql
CREATE ROLE norns_history LOGIN PASSWORD '...' IN ROLE norns_history_reader;
-- recommended: hide other sessions' SQL text from this login
ALTER ROLE norns_history SET track_activities = off;
```

```
HISTORY_DATABASE_URL=ecto://norns_history:...@host/norns
```

Without it, `history_query` is not offered; describe and search still work.
If the migrating user could not create the role, run the CREATE ROLE and the
GRANTs from the migration as an operator.
