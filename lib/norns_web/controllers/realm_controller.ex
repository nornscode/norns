defmodule NornsWeb.RealmController do
  use NornsWeb, :controller

  alias Norns.Realms
  alias Norns.Realms.Definition
  alias Norns.Agents.Graph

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

  def put_definition(conn, %{"realm" => ref} = params) do
    tenant = conn.assigns.current_tenant

    with {:ok, realm} <- realm_for_push(conn, ref, params) do
      case Definition.push(tenant.id, realm, Map.take(params, ["subagents", "channels"])) do
        {:ok, result} ->
          roles = result.agents |> Graph.for_agents() |> Graph.roles()

          json(conn, %{
            data: %{
              realm: NornsWeb.JSON.realm(realm),
              version: result.version,
              changed: result.changed,
              diff: result.diff,
              summary: Definition.summarize(result.diff),
              kept: result.kept,
              agents: Enum.map(result.agents, &NornsWeb.JSON.agent(&1, roles[&1.id]))
            }
          })

        {:error, errors} ->
          conn |> put_status(422) |> json(%{error: errors})
      end
    end
  end

  def show_definition(conn, %{"realm" => ref}) do
    with {:ok, realm} <- fetch_realm(conn, ref) do
      case Definition.latest(realm.id) do
        nil -> conn |> put_status(404) |> json(%{error: "this realm has no definition yet"})
        version -> json(conn, %{data: version_json(version, true)})
      end
    end
  end

  def versions(conn, %{"realm" => ref}) do
    with {:ok, realm} <- fetch_realm(conn, ref) do
      json(conn, %{data: Enum.map(Definition.list_versions(realm.id), &version_json(&1, false))})
    end
  end

  defp version_json(version, with_definition?) do
    base = %{number: version.number, diff: version.diff, summary: Definition.summarize(version.diff), inserted_at: version.inserted_at}
    if with_definition?, do: Map.put(base, :definition, version.definition), else: base
  end

  defp fetch_realm(conn, ref) do
    tenant_id = conn.assigns.current_tenant.id

    with %Realms.Realm{} = realm <- Realms.resolve(tenant_id, ref),
         true <- Realms.allowed?(NornsWeb.RealmScope.realms(conn), realm.id) do
      {:ok, realm}
    else
      _ -> conn |> put_status(404) |> json(%{error: "not found"})
    end
  end

  # A push names its realm by slug. A key over every realm may push to one
  # that doesn't exist yet: that creates it, so a new app is one call.
  defp realm_for_push(conn, ref, params) do
    tenant_id = conn.assigns.current_tenant.id

    case {Realms.resolve(tenant_id, ref), NornsWeb.RealmScope.realms(conn)} do
      {nil, :all} ->
        case Realms.create_realm(tenant_id, %{"slug" => ref, "name" => Map.get(params, "name") || ref}) do
          {:ok, realm} -> {:ok, realm}
          {:error, cs} -> conn |> put_status(422) |> json(%{error: format_errors(cs)})
        end

      _ ->
        fetch_realm(conn, ref)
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
