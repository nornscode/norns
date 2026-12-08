defmodule Norns.Repo.Migrations.IndexRunEventsLlmUsage do
  use Ecto.Migration

  # The costs page sums usage over a tenant's LLM events in a window of days.
  def change do
    create index(:run_events, [:tenant_id, :inserted_at],
             where: "event_type IN ('llm_response', 'context_compacted')",
             name: :run_events_llm_usage_index
           )
  end
end
