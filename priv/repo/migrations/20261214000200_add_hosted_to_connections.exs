defmodule Norns.Repo.Migrations.AddHostedToConnections do
  use Ecto.Migration

  def change do
    alter table(:connections) do
      add(:hosted, :boolean, null: false, default: false)
    end
  end
end
