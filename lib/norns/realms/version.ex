defmodule Norns.Realms.Version do
  @moduledoc "One pushed definition of a realm's agents, numbered, with what changed from the one before."

  use Ecto.Schema

  schema "realm_versions" do
    field :number, :integer
    field :definition, :map
    field :diff, :map, default: %{}

    belongs_to :tenant, Norns.Tenants.Tenant
    belongs_to :realm, Norns.Realms.Realm

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
