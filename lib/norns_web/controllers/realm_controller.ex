defmodule NornsWeb.RealmController do
  use NornsWeb, :controller

  alias Norns.Realms

  # index answers any api key with the realms it can see; create and delete
  # sit behind NornsWeb.Plugs.RequireAllRealms.

  def index(conn, _params) do
    tenant = conn.assigns.current_tenant
    realms = Realms.list_realms(tenant.id, NornsWeb.RealmScope.realms(conn))
    json(conn, %{data: Enum.map(realms, &NornsWeb.JSON.realm/1)})
  end

  def create(conn, params) do
    tenant = conn.assigns.current_tenant

    case Realms.create_realm(tenant.id, Map.take(params, ["name", "slug"])) do
      {:ok, realm} ->
        conn |> put_status(201) |> json(%{data: NornsWeb.JSON.realm(realm)})

      {:error, changeset} ->
        conn |> put_status(422) |> json(%{error: format_errors(changeset)})
    end
  end

  def delete(conn, %{"id" => id}) do
    tenant = conn.assigns.current_tenant

    case Realms.delete_realm(tenant.id, id) do
      {:ok, _} -> send_resp(conn, 204, "")
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
      {:error, :default_realm} -> conn |> put_status(409) |> json(%{error: "the default realm cannot be deleted"})
      {:error, :not_empty} -> conn |> put_status(409) |> json(%{error: "realm still has agents"})
    end
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
