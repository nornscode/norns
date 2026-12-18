defmodule NornsWeb.ConnectionController do
  @moduledoc """
  Connections: messaging identities an Account's Agents share
  (`Norns.Connections`). Secrets are write-only: a create or update may set
  them under `secrets`; responses name the ones set, never their values.
  """

  use NornsWeb, :controller

  alias Norns.Connections
  alias Norns.Connections.{Catalog, Gateways}

  def index(conn, _params) do
    account = conn.assigns.current_account

    data =
      account.id
      |> Connections.list_connections(NornsWeb.AgentScope.agents(conn))
      |> Enum.map(&connection_json/1)

    json(conn, %{data: data})
  end

  @doc "The connectors this account can connect: first-party ones and any its gateways declare."
  def connectors(conn, _params) do
    json(conn, %{data: Catalog.directory(Gateways.declared(conn.assigns.current_account.id))})
  end

  def create(conn, params) do
    account = conn.assigns.current_account

    with {:ok, agent_id} <- connection_agent(conn, params) do
      attrs =
        params
        |> Map.take(["name", "connector", "config", "enabled", "hosted"])
        |> Map.merge(%{"account_id" => account.id, "agent_id" => agent_id})

      case Connections.create_connection(attrs, Map.get(params, "secrets")) do
        {:ok, connection} -> conn |> put_status(201) |> json(%{data: connection_json(connection)})
        {:error, :invalid_secrets} -> secrets_error(conn)
        {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      {:error, message} -> conn |> put_status(422) |> json(%{error: %{agent: [message]}})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, connection} <- fetch(conn, id) do
      data =
        connection
        |> connection_json()
        |> Map.put(:bindings, Enum.map(Connections.bindings(connection), &binding_json/1))

      json(conn, %{data: data})
    else
      error -> fail(conn, error)
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, connection} <- fetch(conn, id),
         {:ok, attrs} <- update_attrs(conn, params) do
      case Connections.update_connection(connection, attrs, Map.get(params, "secrets")) do
        {:ok, connection} -> json(conn, %{data: connection_json(connection)})
        {:error, :invalid_secrets} -> secrets_error(conn)
        {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      error -> fail(conn, error)
    end
  end

  # `agent` (or `agent_id`) given changes who may use the connection: an
  # Agent within the key's scope, or empty for any Agent (an all-agent key).
  defp update_attrs(conn, params) do
    attrs = Map.take(params, ["name", "config", "enabled", "hosted"])

    if Map.has_key?(params, "agent") or Map.has_key?(params, "agent_id") do
      case connection_agent(conn, params) do
        {:ok, agent_id} -> {:ok, Map.put(attrs, "agent_id", agent_id)}
        {:error, message} -> {:error, {:agent, message}}
      end
    else
      {:ok, attrs}
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, connection} <- fetch(conn, id) do
      {:ok, _} = Connections.delete_connection(connection)
      send_resp(conn, 204, "")
    else
      error -> fail(conn, error)
    end
  end

  def messages(conn, %{"connection_id" => id} = params) do
    with {:ok, connection} <- fetch(conn, id) do
      limit =
        params
        |> Map.get("limit", "50")
        |> to_string()
        |> Integer.parse()
        |> case do
          {n, _} -> n |> max(1) |> min(200)
          :error -> 50
        end

      data = Enum.map(Connections.list_messages(connection.id, limit), &message_json/1)
      json(conn, %{data: data})
    else
      error -> fail(conn, error)
    end
  end

  @doc """
  Add a route: `agent` (id or slug, within the key's scope), `subagent`
  (name), optional `match` and `conversation`, as in a channel.
  """
  def create_route(conn, %{"connection_id" => id} = params) do
    with {:ok, connection} <- fetch_for_route(conn, id),
         {:ok, agent} <- NornsWeb.AgentScope.agent_for_create(conn, params) do
      attrs = %{
        "agent_id" => agent.id,
        "subagent" => params["subagent"],
        "match" => params["match"],
        "conversation" => params["conversation"]
      }

      case Connections.create_route(connection, attrs) do
        {:ok, route} ->
          conn |> put_status(201) |> json(%{data: route_json(route, agent)})

        {:error, :agent} ->
          fail(conn, {:error, {:agent, "may not use this connection"}})

        {:error, :subagent} ->
          conn |> put_status(422) |> json(%{error: %{subagent: ["is not a live subagent of the Agent"]}})

        {:error, changeset} ->
          conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      {:error, message} when is_binary(message) -> fail(conn, {:error, {:agent, message}})
      error -> fail(conn, error)
    end
  end

  def delete_route(conn, %{"connection_id" => id, "id" => route_id}) do
    scope = NornsWeb.AgentScope.agents(conn)

    with {:ok, connection} <- fetch_for_route(conn, id),
         %{} = route <- Connections.get_route(connection, route_id),
         true <- scope == :all or route.agent_id in scope do
      {:ok, _} = Connections.delete_route(connection, route)
      send_resp(conn, 204, "")
    else
      {:error, _} = error -> fail(conn, error)
      _ -> fail(conn, {:error, :not_found})
    end
  end

  defp fail(conn, {:error, :not_found}),
    do: conn |> put_status(404) |> json(%{error: "not found"})

  defp fail(conn, {:error, {:agent, message}}),
    do: conn |> put_status(422) |> json(%{error: %{agent: [message]}})

  defp secrets_error(conn) do
    conn
    |> put_status(422)
    |> json(%{error: %{secrets: ["must be a map of lowercase names to strings"]}})
  end

  # A key over every agent may leave the agent out: any Agent may then bind
  # the connection. A narrower key's connection belongs to one of its agents.
  defp connection_agent(conn, params) do
    named? =
      Map.get(params, "agent") not in [nil, ""] or Map.get(params, "agent_id") not in [nil, ""]

    if NornsWeb.AgentScope.agents(conn) == :all and not named? do
      {:ok, nil}
    else
      with {:ok, agent} <- NornsWeb.AgentScope.agent_for_create(conn, params), do: {:ok, agent.id}
    end
  end

  # A creator key routes its Agents on the account's open connections too:
  # any Agent's definition may bind those already. It still sees nothing
  # else of them, and touches only its own Agents' routes.
  defp fetch_for_route(conn, id) do
    case {fetch(conn, id), conn.assigns[:creator]} do
      {{:error, :not_found}, %{}} ->
        case Connections.get_connection(conn.assigns.current_account.id, id) do
          %{agent_id: nil} = connection -> {:ok, connection}
          _ -> {:error, :not_found}
        end

      {result, _} ->
        result
    end
  end

  defp fetch(conn, id) do
    case Connections.get_connection(
           conn.assigns.current_account.id,
           id,
           NornsWeb.AgentScope.agents(conn)
         ) do
      nil -> {:error, :not_found}
      connection -> {:ok, connection}
    end
  end

  def connection_json(connection) do
    %{
      id: connection.id,
      name: connection.name,
      connector: connection.connector,
      agent_id: connection.agent_id,
      config: connection.config,
      secrets_set: connection.secret_names,
      enabled: connection.enabled,
      hosted: connection.hosted,
      status: connection.status,
      status_detail: connection.status_detail,
      status_at: connection.status_at,
      identity: connection.identity,
      gateway: Gateways.owner_worker(connection.id),
      inserted_at: connection.inserted_at,
      updated_at: connection.updated_at
    }
  end

  defp binding_json(%{agent: agent, channel: channel, route: route}) do
    %{
      agent: agent.slug,
      agent_id: agent.id,
      channel: channel["name"],
      subagent: channel["subagent"],
      match: channel["match"],
      route_id: route && route.id
    }
  end

  defp route_json(route, agent) do
    %{
      id: route.id,
      agent: agent.slug,
      agent_id: agent.id,
      subagent: route.subagent,
      match: route.match,
      conversation: route.conversation,
      inserted_at: route.inserted_at
    }
  end

  defp message_json(m) do
    %{
      id: m.id,
      direction: m.direction,
      status: m.status,
      text: m.text,
      detail: m.detail,
      address: m.address,
      channel: m.channel,
      conversation_key: m.conversation_key,
      agent_id: m.agent_id,
      subagent_id: m.subagent_id,
      run_id: m.run_id,
      inserted_at: m.inserted_at
    }
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  def action(conn, _) do
    case apply(__MODULE__, action_name(conn), [conn, conn.params]) do
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
      conn -> conn
    end
  end
end
