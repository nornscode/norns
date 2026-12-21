defmodule Norns.Repo.Migrations.AddPersonToCredentials do
  use Ecto.Migration

  # A credential may belong to one person (a run caller id, e.g.
  # "builder-app:42"): it is used only on runs acting for them, ahead of the
  # account's credential of the same name. Names stay unique among the
  # account's shared credentials, and per person.
  def change do
    alter table(:credentials) do
      add :person, :string
    end

    drop unique_index(:credentials, [:account_id, :name])
    create unique_index(:credentials, [:account_id, :name], where: "person IS NULL", name: :credentials_account_id_name_index)
    create unique_index(:credentials, [:account_id, :name, :person], where: "person IS NOT NULL", name: :credentials_account_id_name_person_index)
  end
end
