defmodule Norns.Repo.Migrations.AddHistorySearch do
  @moduledoc """
  Full-text search over the run log, for the `history_search` built-in.

  `norns_event_text/2` is the plaintext of an event that a person or model
  wrote: a user message, a model's reply, a tool call's name and arguments, a
  tool result, a run's output or error, a question to a human. Anything else
  (requests, checkpoints, envelope-only events) is NULL and stays out of the
  index, and so does content a worker encrypted (`$enc` blocks), which core
  cannot read. The history tools' own calls and results are left out too, so
  a search never finds earlier searches. Built concurrently so the index can go onto a live log.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute """
    CREATE OR REPLACE FUNCTION norns_content_text(c jsonb) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
      SELECT CASE
        WHEN c IS NULL THEN NULL
        WHEN jsonb_typeof(c) = 'string' THEN c #>> '{}'
        WHEN jsonb_typeof(c) = 'object' AND c ? '$enc' THEN NULL
        WHEN jsonb_typeof(c) IN ('object', 'array') THEN c::text
        ELSE NULL
      END
    $$
    """

    execute """
    CREATE OR REPLACE FUNCTION norns_event_text(event_type text, payload jsonb) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
      SELECT CASE WHEN event_type IN ('tool_call', 'tool_result') AND payload ->> 'name' LIKE 'history\\_%' THEN NULL
      ELSE NULLIF(CASE event_type
        WHEN 'user_message' THEN public.norns_content_text(payload -> 'content')
        WHEN 'llm_response' THEN public.norns_content_text(payload -> 'content')
        WHEN 'tool_call' THEN concat_ws(' ', payload ->> 'name', public.norns_content_text(payload -> 'arguments'))
        WHEN 'tool_result' THEN concat_ws(' ', payload ->> 'name', public.norns_content_text(payload -> 'content'))
        WHEN 'run_completed' THEN public.norns_content_text(payload -> 'output')
        WHEN 'run_failed' THEN concat_ws(' ', payload ->> 'error_class', public.norns_content_text(payload -> 'error'))
        WHEN 'waiting_for_user' THEN public.norns_content_text(payload -> 'question')
        WHEN 'user_response' THEN public.norns_content_text(payload -> 'content')
        ELSE NULL
      END, '') END
    $$
    """

    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS run_events_history_search_idx
    ON run_events USING gin (to_tsvector('english', norns_event_text(event_type, payload)))
    WHERE norns_event_text(event_type, payload) IS NOT NULL
    """

    # A run's opening message lives on the run, not in the log.
    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS runs_history_search_idx
    ON runs USING gin (to_tsvector('english', input ->> 'user_message'))
    WHERE input ->> 'user_message' IS NOT NULL
    """
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS runs_history_search_idx"
    execute "DROP INDEX CONCURRENTLY IF EXISTS run_events_history_search_idx"
    execute "DROP FUNCTION IF EXISTS norns_event_text(text, jsonb)"
    execute "DROP FUNCTION IF EXISTS norns_content_text(jsonb)"
  end
end
