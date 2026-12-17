defmodule Norns.Repo.Migrations.AddKindToCredentials do
  use Ecto.Migration

  # "secret" (stored as-is) or "github_app" (an App's private key; the
  # gateway mints an installation token per request). OAuth credentials
  # keep oauth_provider and stay "secret" here.
  def change do
    alter table(:credentials) do
      add :kind, :string, null: false, default: "secret"
    end
  end
end
