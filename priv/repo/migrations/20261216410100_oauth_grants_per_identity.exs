defmodule Norns.Repo.Migrations.OauthGrantsPerIdentity do
  use Ecto.Migration

  # A person may sign in several accounts at one provider (work and personal
  # Google): one grant per signed-in identity, not one per person.
  def up do
    drop_if_exists(unique_index(:oauth_grants, [:agent_id, :provider_id, :person_id]))

    create(
      unique_index(:oauth_grants, [:agent_id, :provider_id, :person_id, "coalesce(identity, '')"],
        name: :oauth_grants_person_identity_index
      )
    )

    create(index(:oauth_grants, [:agent_id, :provider_id, :person_id]))
  end

  def down do
    drop_if_exists(index(:oauth_grants, [:agent_id, :provider_id, :person_id]))
    drop_if_exists(index(:oauth_grants, [], name: :oauth_grants_person_identity_index))
    create(unique_index(:oauth_grants, [:agent_id, :provider_id, :person_id]))
  end
end
