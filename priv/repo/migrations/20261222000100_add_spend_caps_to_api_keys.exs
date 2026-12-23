defmodule Norns.Repo.Migrations.AddSpendCapsToApiKeys do
  use Ecto.Migration

  # Spend caps on a creator key, over every Agent it made together: one
  # person's limit, when an app gives each of its users a key.
  def change do
    alter table(:api_keys) do
      add :hourly_cap_usd, :decimal
      add :daily_cap_usd, :decimal
    end
  end
end
