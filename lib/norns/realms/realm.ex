defmodule Norns.Realms.Realm do
  @moduledoc """
  An isolation level between a tenant and its agents.

  Agents and their runs live in exactly one realm. An agent sees, launches
  and inspects only the agents and runs of its own realm; an API key may be
  limited to some realms; a run webhook may hear one realm or all of them.
  Every tenant has a `default` realm, which is where anything that never
  names a realm lands.

  Realms say *who sees what*. Gards say *where tools run*. The two are
  independent: workers and gards are tenant-wide infrastructure, and an
  agent in any realm can dispatch into any gard of the tenant.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "realms" do
    field :name, :string
    field :slug, :string

    belongs_to :tenant, Norns.Tenants.Tenant

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(realm, attrs) do
    realm
    |> cast(attrs, [:tenant_id, :name, :slug])
    |> put_slug()
    |> validate_required([:tenant_id, :name, :slug])
    |> validate_length(:name, min: 1, max: 100)
    |> validate_format(:slug, ~r/^[a-z0-9][a-z0-9-]{0,62}$/,
      message: "lowercase letters, digits and dashes, 63 at most"
    )
    |> unique_constraint(:slug, name: :realms_tenant_id_slug_index, message: "a realm with this slug already exists")
    |> foreign_key_constraint(:tenant_id)
  end

  # A slug left out is made from the name: "GoodHype Prod" -> "goodhype-prod".
  defp put_slug(changeset) do
    case {get_field(changeset, :slug), get_field(changeset, :name)} do
      {slug, name} when slug in [nil, ""] and is_binary(name) ->
        slug =
          name
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/, "-")
          |> String.trim("-")
          |> String.slice(0, 63)

        put_change(changeset, :slug, slug)

      _ ->
        changeset
    end
  end
end
