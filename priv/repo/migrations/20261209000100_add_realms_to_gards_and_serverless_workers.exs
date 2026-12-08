defmodule Norns.Repo.Migrations.AddRealmsToGardsAndServerlessWorkers do
  use Ecto.Migration

  # Gards and serverless workers serve realms, like worker connections:
  # `realm_ids` lists the realms whose runs they may serve, NULL means every
  # realm. Everything that exists today moves into the tenant's default
  # realm, where every agent already lives, so nothing changes for it.
  def up do
    alter table(:gards) do
      add :realm_ids, {:array, :bigint}
    end

    alter table(:serverless_workers) do
      add :realm_ids, {:array, :bigint}
    end

    flush()

    for table <- ["gards", "serverless_workers"] do
      execute """
      UPDATE #{table} t SET realm_ids = ARRAY[r.id]
      FROM realms r WHERE r.tenant_id = t.tenant_id AND r.slug = 'default'
      """
    end
  end

  def down do
    alter table(:gards) do
      remove :realm_ids
    end

    alter table(:serverless_workers) do
      remove :realm_ids
    end
  end
end
