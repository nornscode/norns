defmodule Norns.Repo.Migrations.CreateOauthLinks do
  use Ecto.Migration

  # Short sign-in links (`/s/<code>`): what a link is for lives here, not in
  # the URL. Only a hash of the code is kept. Single use, 15 minutes.
  def change do
    create table(:oauth_links) do
      add(:account_id, references(:accounts, on_delete: :delete_all), null: false)
      add(:agent_id, references(:agents, on_delete: :delete_all), null: false)
      add(:provider_id, references(:oauth_providers, on_delete: :delete_all), null: false)
      add(:code_hash, :binary, null: false)
      add(:person_id, :string, null: false)
      add(:person_name, :string)
      add(:run_id, :integer)
      # PKCE verifier seed, as the signed token carried before.
      add(:nonce, :string, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:used_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:oauth_links, [:code_hash]))
    create(index(:oauth_links, [:expires_at]))
  end
end
