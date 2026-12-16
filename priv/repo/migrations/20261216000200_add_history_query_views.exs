defmodule Norns.Repo.Migrations.AddHistoryQueryViews do
  @moduledoc """
  Read-only SQL over the run log, for the `history_query` built-in.

  The model's SQL runs on its own connection, logged in as a role that is a
  member of `norns_history_reader` and of nothing else. That role can read
  the views in the `history` schema and no table. Each view shows only the
  rows of the account and Agents named by a grant in `history.grants`, found
  by the token the connection set for this one query; the reader cannot read
  the grants, so it cannot learn another query's token. Views are owned by
  the migrating role and are security barriers, so a predicate in the
  model's SQL never runs ahead of the scope check.

  Creating the role needs CREATEROLE. Where the migrating user lacks it the
  views are still created and `history_query` stays unavailable until an
  operator creates the role (see `docs/history.md`).
  """
  use Ecto.Migration

  def up do
    execute "CREATE SCHEMA IF NOT EXISTS history"

    execute """
    CREATE TABLE history.grants (
      token text PRIMARY KEY,
      account_id bigint NOT NULL,
      agent_ids bigint[] NOT NULL,
      expires_at timestamptz NOT NULL
    )
    """

    execute "REVOKE ALL ON history.grants FROM PUBLIC"

    # The scope check every view shares.
    execute """
    CREATE FUNCTION history.in_scope(row_account_id bigint, row_agent_id bigint) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, history AS $$
      SELECT EXISTS (
        SELECT 1 FROM history.grants g
        WHERE g.token = current_setting('norns.history_token', true)
          AND g.expires_at > now()
          AND g.account_id = row_account_id
          AND row_agent_id = ANY (g.agent_ids)
      )
    $$
    """

    execute "REVOKE ALL ON FUNCTION history.in_scope(bigint, bigint) FROM PUBLIC"

    execute """
    CREATE VIEW history.runs WITH (security_barrier) AS
    SELECT r.id,
           s.name AS subagent,
           c.key AS conversation,
           r.status,
           r.trigger_type,
           r.input ->> 'user_message' AS task,
           r.output,
           r.failure_metadata ->> 'error' AS error,
           r.parent_run_id,
           r.origin_run_id,
           r.origin ->> 'kind' AS origin,
           r.input_tokens,
           r.output_tokens,
           r.inserted_at AS started_at,
           r.updated_at
    FROM public.runs r
    JOIN public.subagents s ON s.id = r.subagent_id
    LEFT JOIN public.conversations c ON c.id = r.conversation_id
    WHERE history.in_scope(r.account_id, r.agent_id)
    """

    execute """
    CREATE VIEW history.events WITH (security_barrier) AS
    SELECT e.run_id,
           e.sequence,
           e.event_type,
           CASE WHEN e.event_type IN ('tool_call', 'tool_result') THEN e.payload ->> 'name' END AS tool,
           CASE WHEN e.event_type = 'tool_result' THEN (e.payload ->> 'is_error')::boolean END AS is_error,
           public.norns_event_text(e.event_type, e.payload) AS text,
           e.payload,
           e.inserted_at AS at
    FROM public.run_events e
    JOIN public.runs r ON r.id = e.run_id
    WHERE history.in_scope(r.account_id, r.agent_id)
    """

    execute """
    CREATE VIEW history.conversations WITH (security_barrier) AS
    SELECT c.id,
           c.key,
           s.name AS subagent,
           c.title,
           c.summary,
           c.message_count,
           c.inserted_at AS started_at,
           c.updated_at
    FROM public.conversations c
    JOIN public.subagents s ON s.id = c.subagent_id
    WHERE history.in_scope(c.account_id, s.agent_id)
    """

    execute """
    CREATE VIEW history.subagents WITH (security_barrier) AS
    SELECT s.id, s.name, s.purpose, s.inserted_at AS created_at
    FROM public.subagents s
    WHERE history.in_scope(s.account_id, s.agent_id)
    """

    execute """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'norns_history_reader') THEN
        CREATE ROLE norns_history_reader NOLOGIN;
      END IF;
    EXCEPTION WHEN insufficient_privilege THEN
      RAISE NOTICE 'norns_history_reader not created (no CREATEROLE); history_query stays off until an operator creates it';
    END
    $$
    """

    grant_reader()
  end

  def down do
    execute "DROP SCHEMA IF EXISTS history CASCADE"
  end

  defp grant_reader do
    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'norns_history_reader') THEN
        GRANT USAGE ON SCHEMA history TO norns_history_reader;
        GRANT EXECUTE ON FUNCTION history.in_scope(bigint, bigint) TO norns_history_reader;
        GRANT SELECT ON history.runs, history.events, history.conversations, history.subagents TO norns_history_reader;
      END IF;
    END
    $$
    """
  end
end
