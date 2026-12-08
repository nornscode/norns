defmodule Norns.Repo.Migrations.CreateRealms do
  use Ecto.Migration

  # Realms: an isolation level between a tenant and its agents. Agents and
  # runs belong to exactly one realm; a run webhook belongs to one or, with
  # no realm, hears every realm. Every tenant gets a "default" realm and
  # everything that exists today moves into it, so nothing changes for a
  # client that never names a realm.
  #
  # Also moves the tenant's full-power keys out of `tenants.api_keys` into
  # the `api_keys` table as `api` keys over all realms, so that they can be
  # listed and revoked. A value that cannot move (its token or name already
  # taken there) stays in the map, where it keeps working as before.
  def up do
    create table(:realms) do
      add :tenant_id, references(:tenants), null: false
      add :name, :string, null: false
      add :slug, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:realms, [:tenant_id, :slug])

    flush()

    execute """
    INSERT INTO realms (tenant_id, name, slug, inserted_at, updated_at)
    SELECT id, 'Default', 'default', now(), now() FROM tenants
    """

    alter table(:agents) do
      add :realm_id, references(:realms)
    end

    alter table(:runs) do
      add :realm_id, references(:realms)
    end

    alter table(:run_webhooks) do
      add :realm_id, references(:realms, on_delete: :delete_all)
    end

    flush()

    execute """
    UPDATE agents a SET realm_id = r.id
    FROM realms r WHERE r.tenant_id = a.tenant_id AND r.slug = 'default'
    """

    execute """
    UPDATE runs SET realm_id = a.realm_id
    FROM agents a WHERE a.id = runs.agent_id
    """

    execute "ALTER TABLE agents ALTER COLUMN realm_id SET NOT NULL"
    execute "ALTER TABLE runs ALTER COLUMN realm_id SET NOT NULL"

    create index(:agents, [:realm_id])
    create index(:runs, [:tenant_id, :realm_id, :inserted_at])

    execute """
    INSERT INTO api_keys (tenant_id, name, token, scope, inserted_at, updated_at)
    SELECT t.id, e.key, e.value, '{"kind": "api", "realms": "all"}'::jsonb, now(), now()
    FROM tenants t, jsonb_each_text(t.api_keys) e
    ON CONFLICT DO NOTHING
    """

    execute """
    UPDATE tenants t SET api_keys = COALESCE(
      (SELECT jsonb_object_agg(e.key, e.value)
       FROM jsonb_each_text(t.api_keys) e
       WHERE NOT EXISTS (
         SELECT 1 FROM api_keys k
         WHERE k.tenant_id = t.id AND k.token = e.value AND k.scope->>'kind' = 'api'
       )),
      '{}'::jsonb)
    """
  end

  def down do
    # All-realm api keys go back into the map; realm-scoped ones have no
    # equivalent there and are dropped.
    execute """
    UPDATE tenants t SET api_keys = t.api_keys || COALESCE(
      (SELECT jsonb_object_agg(k.name, k.token) FROM api_keys k
       WHERE k.tenant_id = t.id AND k.scope->>'kind' = 'api' AND k.scope->>'realms' = 'all'),
      '{}'::jsonb)
    """

    execute "DELETE FROM api_keys WHERE scope->>'kind' = 'api'"

    drop index(:runs, [:tenant_id, :realm_id, :inserted_at])
    drop index(:agents, [:realm_id])

    alter table(:run_webhooks) do
      remove :realm_id
    end

    alter table(:runs) do
      remove :realm_id
    end

    alter table(:agents) do
      remove :realm_id
    end

    drop table(:realms)
  end
end
