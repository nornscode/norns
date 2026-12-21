defmodule Norns.Repo.Migrations.AddMintedByToApiKeys do
  use Ecto.Migration

  # The key that made a creator key (`mints_creator_keys`), so an app sees
  # and manages only its own users' keys. Revoking the app's key leaves the
  # keys it made working, for the account's admin keys to manage.
  def change do
    alter table(:api_keys) do
      add :minted_by_key_id, references(:api_keys, on_delete: :nilify_all)
    end

    create index(:api_keys, [:minted_by_key_id])
  end
end
