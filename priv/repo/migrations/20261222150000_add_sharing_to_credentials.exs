defmodule Norns.Repo.Migrations.AddSharingToCredentials do
  use Ecto.Migration

  # A credential with no `agent_id` used to serve any Agent that named it.
  # Now it serves the Agents it is shared with. Existing ones stay shared with
  # the Agents that use them today: a live subagent, or the Agent's model
  # keys, names the credential.
  def up do
    alter table(:credentials) do
      add :shared_with, {:array, :bigint}, null: false, default: []
      add :every_agent, :boolean, null: false, default: false
    end

    execute """
    UPDATE credentials c
    SET shared_with = ARRAY(
      SELECT DISTINCT a.id
      FROM agents a
      LEFT JOIN subagents s ON s.agent_id = a.id AND s.archived_at IS NULL
      WHERE a.account_id = c.account_id
        AND ((jsonb_typeof(s.model_config #> '{tools,credentials}') = 'array'
              AND (s.model_config #> '{tools,credentials}') @> to_jsonb(c.name::text))
             OR EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE(a.model_keys, '{}'::jsonb)) k WHERE k.value = c.name))
      ORDER BY a.id
    )
    WHERE c.agent_id IS NULL
    """
  end

  def down do
    alter table(:credentials) do
      remove :shared_with
      remove :every_agent
    end
  end
end
