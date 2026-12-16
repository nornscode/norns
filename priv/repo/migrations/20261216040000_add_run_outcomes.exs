defmodule Norns.Repo.Migrations.AddRunOutcomes do
  @moduledoc """
  Outcomes on runs (`Norns.Runs.Outcomes`): `outcome` events in the run log.

  An index over just those events, for a run's newest outcome and for
  filtering runs by it. And `norns_event_text/2` learns the `outcome` event
  (its label and note), so the history tools find outcomes. Replacing the
  function does not rebuild `run_events_history_search_idx`; it needs no
  rebuild, because the text of every other event type is unchanged and no
  `outcome` events exist before this migration.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS run_events_outcomes_idx
    ON run_events (run_id, sequence DESC)
    WHERE event_type = 'outcome'
    """

    execute event_text(true)
  end

  def down do
    execute event_text(false)
    execute "DROP INDEX CONCURRENTLY IF EXISTS run_events_outcomes_idx"
  end

  defp event_text(outcomes?) do
    outcome = if outcomes?, do: "WHEN 'outcome' THEN concat_ws(' ', payload ->> 'label', payload ->> 'text')", else: ""

    """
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
        #{outcome}
        ELSE NULL
      END, '') END
    $$
    """
  end
end
