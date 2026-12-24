defmodule Norns.Repo.Migrations.TieHooksAndTriggersToTheirAccount do
  use Ecto.Migration

  # A hook or trigger points at a subagent of its own account. The changesets
  # check it; this makes Postgres check it too, on every new or changed row.
  #
  # The constraints are NOT VALID: rows already written are not checked, so a
  # mismatched row left by older data cannot fail the migration. Such a row
  # never fires (`Norns.Triggers`, `Norns.Subagents.Registry`). To find them:
  #
  #   SELECT 'hooks', h.id FROM hooks h JOIN subagents s ON s.id = h.subagent_id
  #     WHERE s.account_id <> h.account_id
  #   UNION ALL
  #   SELECT 'triggers', t.id FROM triggers t JOIN subagents s ON s.id = t.subagent_id
  #     WHERE s.account_id <> t.account_id;
  #
  # Once none is left, `ALTER TABLE ... VALIDATE CONSTRAINT` checks the rest.
  # DEFERRABLE only so a test can write such a row inside its own
  # transaction; it is checked at once otherwise.

  @tables ~w(hooks triggers)

  def up do
    create unique_index(:subagents, [:id, :account_id], name: :subagents_id_account_id_index)

    for t <- @tables do
      execute """
      ALTER TABLE #{t} ADD CONSTRAINT #{t}_subagent_account_fkey
        FOREIGN KEY (subagent_id, account_id) REFERENCES subagents (id, account_id)
        DEFERRABLE INITIALLY IMMEDIATE NOT VALID
      """
    end
  end

  def down do
    for t <- @tables do
      execute "ALTER TABLE #{t} DROP CONSTRAINT #{t}_subagent_account_fkey"
    end

    drop index(:subagents, [:id, :account_id], name: :subagents_id_account_id_index)
  end
end
