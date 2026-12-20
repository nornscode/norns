defmodule Norns.Repo.Migrations.HashApiKeyTokens do
  use Ecto.Migration

  # API keys keep only the SHA-256 of their token (`Norns.Accounts.ApiKey`),
  # so a database leak no longer hands out working keys. Existing tokens
  # are hashed in place and keep working; the plaintext column goes.
  def up do
    alter table(:api_keys) do
      add :token_hash, :binary
    end

    execute "UPDATE api_keys SET token_hash = sha256(convert_to(token, 'UTF8'))"

    alter table(:api_keys) do
      modify :token_hash, :binary, null: false
    end

    create unique_index(:api_keys, [:token_hash])
    drop_if_exists index(:api_keys, [:token])

    alter table(:api_keys) do
      remove :token
    end
  end

  def down do
    raise Ecto.MigrationError, message: "api key tokens are hashed; the plaintext cannot be restored"
  end
end
