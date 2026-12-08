defmodule NornsWeb.RealmScope do
  @moduledoc """
  The realm scope of a request (`NornsWeb.Plugs.Auth` assigns it), and the
  realm a new agent or run webhook lands in.
  """

  alias Norns.Realms

  @doc "The request's realm scope: `:all` or a list of realm ids."
  def realms(%Plug.Conn{assigns: assigns}), do: Map.get(assigns, :realms, :all)

  @doc """
  Whether a create may point at `agent_id`. A key over all realms is left
  to the changeset's own tenant check, as before realms; a narrower key
  must name an agent of its realms.
  """
  def agent_allowed?(conn, agent_id) do
    case realms(conn) do
      :all -> true
      scope -> Norns.Agents.agent_in_scope?(conn.assigns.current_tenant.id, agent_id, scope)
    end
  end

  @doc """
  The realm a create lands in, from the `realm` param (an id or a slug) or
  `realm_id`. Left out: the tenant's default realm for a key over all
  realms, the one realm of a key over one. A key over several must name one.

  `{:ok, realm}` or `{:error, message}`. A realm outside the key's scope is
  reported as not found.
  """
  def realm_for_create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    scope = realms(conn)

    case Map.get(params, "realm") || Map.get(params, "realm_id") do
      ref when ref in [nil, ""] ->
        case scope do
          :all -> {:ok, Realms.default_realm!(tenant_id)}
          [id] -> found(Realms.get_realm(tenant_id, id))
          _ -> {:error, "is required: this key covers several realms"}
        end

      ref ->
        with %Realms.Realm{} = realm <- Realms.resolve(tenant_id, ref),
             true <- Realms.allowed?(scope, realm.id) do
          {:ok, realm}
        else
          _ -> {:error, "not found"}
        end
    end
  end

  defp found(%Realms.Realm{} = realm), do: {:ok, realm}
  defp found(nil), do: {:error, "not found"}
end
