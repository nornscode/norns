defmodule Norns.Repo.Migrations.EncryptWebhookSecrets do
  use Ecto.Migration

  # Secrets that Norns reads back are encrypted with the vault
  # (`Norns.Encrypted`); tokens it is only ever shown are hashed. Existing
  # rows are converted in place and keep working. Needs the same
  # NORNS_VAULT_KEY (or secret_key_base) the app runs with.

  @encrypted [
    {"hooks", "token", true},
    {"hooks", "signing_secret", false},
    {"run_webhooks", "secret", true},
    {"serverless_workers", "secret", true}
  ]

  def up do
    alter table(:hooks), do: add(:token_hash, :binary)
    alter table(:gards), do: add(:claim_token_hash, :binary)
    execute "UPDATE hooks SET token_hash = sha256(convert_to(token, 'UTF8'))"
    execute "UPDATE gards SET claim_token_hash = sha256(convert_to(claim_token, 'UTF8'))"
    alter table(:hooks), do: modify(:token_hash, :binary, null: false)
    alter table(:gards), do: modify(:claim_token_hash, :binary, null: false)
    create unique_index(:hooks, [:token_hash])
    alter table(:gards), do: remove(:claim_token)

    convert(:binary, fn value ->
      {:ok, blob} = Norns.Encrypted.dump(value)
      blob
    end)
  end

  # A hashed claim token can't be read back: after a rollback a gard's worker
  # can't claim it again, and the gard has to be created anew.
  def down do
    convert(:text, fn blob ->
      {:ok, value} = Norns.Encrypted.load(blob)
      value || raise "a secret can't be decrypted with this vault key"
    end)

    alter table(:hooks), do: remove(:token_hash)
    create unique_index(:hooks, [:token])

    alter table(:gards), do: add(:claim_token, :string)
    execute "UPDATE gards SET claim_token = encode(claim_token_hash, 'hex')"

    alter table(:gards) do
      modify :claim_token, :string, null: false
      remove :claim_token_hash
    end
  end

  # Replace each column with one of `type` holding `fun` of its values.
  # Dropping hooks.token drops its unique index too.
  defp convert(type, fun) do
    for {table, column, required?} <- @encrypted do
      execute "ALTER TABLE #{table} RENAME COLUMN #{column} TO #{column}_old"
      alter table(table), do: add(String.to_atom(column), type)
      flush()

      %{rows: rows} = repo().query!("SELECT id, #{column}_old FROM #{table} WHERE #{column}_old IS NOT NULL", [], log: false)

      for [id, value] <- rows,
          do: repo().query!("UPDATE #{table} SET #{column} = $1 WHERE id = $2", [fun.(value), id], log: false)

      alter table(table), do: remove(String.to_atom(column <> "_old"))
      if required?, do: alter(table(table), do: modify(String.to_atom(column), type, null: false))
      flush()
    end
  end
end
