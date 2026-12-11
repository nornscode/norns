defmodule Norns.Repo.Migrations.RenameToAccountsAgentsSubagents do
  use Ecto.Migration

  # The model's nouns change: a tenant is an Account, a realm is an Agent, and
  # what was an agent is a Subagent. Tables, foreign keys, indexes,
  # constraints and sequences follow, and the dead weight goes: the tenants'
  # legacy api_keys map, the unused memories table and agents.status.
  #
  # Renames keep every row and id. `down` restores the old names; the dropped
  # columns and table come back empty.

  @fk_tables ~w(conversations hooks triggers tool_call_stats runs)

  def up do
    drop table(:memories)

    alter table(:agents), do: remove(:status)
    alter table(:tenants), do: remove(:api_keys)

    # Order matters: agents must be out of the way before realms takes its name.
    rename table(:agents), to: table(:subagents)
    rename table(:realms), to: table(:agents)
    rename table(:tenants), to: table(:accounts)
    rename table(:realm_versions), to: table(:agent_versions)

    for t <- @fk_tables do
      rename table(t), :agent_id, to: :subagent_id
    end

    for t <- ~w(subagents runs tool_call_stats agent_versions run_webhooks) do
      rename table(t), :realm_id, to: :agent_id
    end

    for t <- ~w(gards serverless_workers) do
      rename table(t), :realm_ids, to: :agent_ids
    end

    for t <- tenant_tables(:up) do
      rename table(t), :tenant_id, to: :account_id
    end

    execute(&rename_names_up/0)

    execute("""
    UPDATE api_keys
    SET scope = (scope - 'realms') || jsonb_build_object('agents', scope->'realms')
    WHERE scope ? 'realms'
    """)
  end

  def down do
    execute("""
    UPDATE api_keys
    SET scope = (scope - 'agents') || jsonb_build_object('realms', scope->'agents')
    WHERE scope ? 'agents'
    """)

    execute(&rename_names_down/0)

    for t <- tenant_tables(:down) do
      rename table(t), :account_id, to: :tenant_id
    end

    for t <- ~w(gards serverless_workers) do
      rename table(t), :agent_ids, to: :realm_ids
    end

    for t <- ~w(subagents runs tool_call_stats agent_versions run_webhooks) do
      rename table(t), :agent_id, to: :realm_id
    end

    for t <- @fk_tables do
      rename table(t), :subagent_id, to: :agent_id
    end

    rename table(:agent_versions), to: table(:realm_versions)
    rename table(:accounts), to: table(:tenants)
    rename table(:agents), to: table(:realms)
    rename table(:subagents), to: table(:agents)

    alter table(:tenants), do: add(:api_keys, :map, default: %{})
    alter table(:agents), do: add(:status, :string, default: "inactive")

    create table(:memories) do
      add :agent_id, references(:agents, on_delete: :delete_all), null: false
      add :tenant_id, references(:tenants, on_delete: :delete_all), null: false
      add :key, :text, null: false
      add :content, :text, null: false
      add :metadata, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create index(:memories, [:tenant_id])
    create unique_index(:memories, [:agent_id, :key])
  end

  # Every table with a tenant_id column at this point (after the table renames).
  defp tenant_tables(:up),
    do: ~w(subagents agents agent_versions api_keys conversations gards hooks run_events run_webhooks runs serverless_workers tool_call_stats triggers)

  defp tenant_tables(:down), do: tenant_tables(:up)

  defp rename_names_up, do: rename_names(%{"agent" => "subagent", "agents" => "subagents", "realm" => "agent", "realms" => "agents", "tenant" => "account", "tenants" => "accounts"})
  defp rename_names_down, do: rename_names(%{"subagent" => "agent", "subagents" => "agents", "agent" => "realm", "agents" => "realms", "account" => "tenant", "accounts" => "tenants"})

  # Index, constraint and sequence names carry the old nouns
  # ("agents_realm_id_fkey"). Each word is mapped at once, through a temporary
  # name, so "realms_pkey" -> "agents_pkey" never meets the old "agents_pkey".
  defp rename_names(map) do
    names = fn sql -> repo().query!(sql).rows end

    indexes = names.("SELECT indexname FROM pg_indexes WHERE schemaname = 'public'")
    seqs = names.("SELECT sequence_name FROM information_schema.sequences WHERE sequence_schema = 'public'")

    fkeys =
      names.("""
      SELECT c.conname, t.relname FROM pg_constraint c
      JOIN pg_class t ON t.oid = c.conrelid
      JOIN pg_namespace n ON n.oid = c.connamespace
      WHERE n.nspname = 'public' AND c.contype = 'f'
      """)

    renames =
      (for([name] <- indexes, do: {"ALTER INDEX", nil, name}) ++
         for([name] <- seqs, do: {"ALTER SEQUENCE", nil, name}) ++
         for([name, table] <- fkeys, do: {"ALTER TABLE", table, name}))
      |> Enum.map(fn {kind, table, name} -> {kind, table, name, map_name(name, map)} end)
      |> Enum.reject(fn {_, _, old, new} -> old == new end)

    for {kind, table, old, new} <- renames, do: repo().query!(rename_sql(kind, table, old, "tmp_" <> new))
    for {kind, table, _old, new} <- renames, do: repo().query!(rename_sql(kind, table, "tmp_" <> new, new))
  end

  defp rename_sql("ALTER TABLE", table, old, new), do: ~s(ALTER TABLE "#{table}" RENAME CONSTRAINT "#{old}" TO "#{new}")
  defp rename_sql(kind, nil, old, new), do: ~s(#{kind} "#{old}" RENAME TO "#{new}")

  defp map_name(name, map) do
    name |> String.split("_") |> Enum.map(&Map.get(map, &1, &1)) |> Enum.join("_")
  end
end
