defmodule Norns.Connections do
  @moduledoc """
  Connections: messaging identities an Account sets up once and its Agents
  share. See `docs/connections.md`.

  The pieces:

    * `Connection` — one identity on a service, with encrypted secrets.
    * A channel in an Agent's definition that names a connection is a
      binding: which of the connection's messages reach which subagent
      (`Norns.Agents.Definition`, `Norns.Connections.Router`). A `Route`
      made on the dashboard is the same thing kept outside the definition.
    * `Norns.Connections.Gateways` — which gateway worker holds each
      connection's listener.
    * `Norns.Connections.Outbound` — replies and questions sent back where
      the run came from.
    * `Message` — every message in or out, for the Connections page.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Agents.Definition
  alias Norns.Connections.{Connection, Message, Route, Vault}

  # ------------------------------------------------------------------ CRUD

  def list_connections(account_id, agents \\ :all) do
    from(c in Connection, where: c.account_id == ^account_id, order_by: c.name)
    |> scope(agents)
    |> Repo.all()
  end

  @doc "A connection by id or name, within `agents` scope."
  def get_connection(account_id, ref, agents \\ :all) do
    query = from(c in Connection, where: c.account_id == ^account_id) |> scope(agents)

    case Integer.parse(to_string(ref)) do
      {id, ""} -> Repo.one(where(query, [c], c.id == ^id))
      _ -> Repo.one(where(query, [c], c.name == ^to_string(ref)))
    end
  end

  def get_connection!(id), do: Repo.get!(Connection, id)

  # A connection open to every agent is seen only by an all-agent scope, the
  # way run webhooks are.
  defp scope(query, :all), do: query
  defp scope(query, ids) when is_list(ids), do: where(query, [c], c.agent_id in ^ids)

  @doc """
  Create a connection. `secrets` is a map of name to string; it is encrypted
  and only its names are kept readable.
  """
  def create_connection(attrs, secrets \\ %{}) do
    with {:ok, secrets} <- clean_secrets(secrets) do
      %Connection{}
      |> Connection.changeset(attrs)
      |> put_secrets(secrets)
      |> Repo.insert()
      |> tap_changed()
    end
  end

  @doc """
  Update a connection. Secrets given are set (an empty string removes one);
  secrets not named are kept.
  """
  def update_connection(%Connection{} = connection, attrs, secrets \\ nil) do
    changeset =
      Connection.changeset(
        connection,
        Map.drop(attrs, ["account_id", :account_id, "connector", :connector])
      )

    changeset =
      case secrets do
        nil ->
          {:ok, changeset}

        given ->
          with {:ok, given} <- clean_secrets(given, allow_empty: true),
               {:ok, current} <- Vault.decrypt(connection.secrets) do
            merged = current |> Map.merge(given) |> Map.reject(fn {_k, v} -> v == "" end)
            {:ok, put_secrets(changeset, merged)}
          else
            {:error, :undecryptable} ->
              {:ok, put_secrets(changeset, Map.reject(given, fn {_k, v} -> v == "" end))}

            error ->
              error
          end
      end

    with {:ok, changeset} <- changeset do
      changeset |> Repo.update() |> tap_changed()
    end
  end

  def delete_connection(%Connection{} = connection) do
    connection |> Repo.delete() |> tap_changed()
  end

  defp put_secrets(changeset, secrets) do
    changeset
    |> Ecto.Changeset.put_change(:secrets, Vault.encrypt(secrets))
    |> Ecto.Changeset.put_change(:secret_names, secrets |> Map.keys() |> Enum.sort())
  end

  defp clean_secrets(secrets, opts \\ [])
  defp clean_secrets(nil, _opts), do: {:ok, %{}}

  defp clean_secrets(secrets, opts) when is_map(secrets) do
    allow_empty = Keyword.get(opts, :allow_empty, false)

    secrets
    |> Enum.reduce_while({:ok, %{}}, fn
      {k, v}, {:ok, acc} when is_binary(v) and (v != "" or allow_empty) ->
        if Regex.match?(~r/\A[a-z0-9_]{1,64}\z/, to_string(k)),
          do: {:cont, {:ok, Map.put(acc, to_string(k), v)}},
          else: {:halt, {:error, :invalid_secrets}}

      {_k, ""}, {:ok, acc} ->
        {:cont, {:ok, acc}}

      _, _ ->
        {:halt, {:error, :invalid_secrets}}
    end)
  end

  defp clean_secrets(_secrets, _opts), do: {:error, :invalid_secrets}

  defp tap_changed({:ok, %Connection{} = connection} = result) do
    broadcast_changed(connection)
    result
  end

  defp tap_changed(other), do: other

  # ---------------------------------------------------------------- pubsub

  @doc "The topic gateways and the Connections page hear an account's connection changes on."
  def topic(account_id), do: "connections:#{account_id}"

  @doc """
  The topic every account's connection changes are also heard on, as
  `{:connection_changed, id}`: for the host (`Norns.Connections.Host`).
  """
  def changes_topic, do: "connections"

  def broadcast_changed(%Connection{} = connection) do
    Phoenix.PubSub.broadcast(
      Norns.PubSub,
      topic(connection.account_id),
      {:connection_changed, connection.id}
    )

    Phoenix.PubSub.broadcast(Norns.PubSub, changes_topic(), {:connection_changed, connection.id})
  end

  def broadcast_message(%Message{} = message) do
    Phoenix.PubSub.broadcast(
      Norns.PubSub,
      topic(message.account_id),
      {:connection_message, message.connection_id}
    )
  end

  # --------------------------------------------------------------- gateway

  @doc """
  What a gateway is handed to start a connection: its name, connector,
  config and decrypted secrets. Secrets leave core only this way.
  """
  def start_payload(%Connection{} = connection) do
    case Vault.decrypt(connection.secrets) do
      {:ok, secrets} ->
        {:ok,
         %{
           id: connection.id,
           name: connection.name,
           connector: connection.connector,
           config: connection.config || %{},
           secrets: secrets
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The connection's scope as an agent scope: one agent, or every agent."
  def agent_scope(%Connection{agent_id: nil}), do: :all
  def agent_scope(%Connection{agent_id: id}), do: [id]

  @doc "Whether `agent_id` may bind the connection."
  def bindable?(%Connection{agent_id: nil}, _agent_id), do: true
  def bindable?(%Connection{agent_id: id}, agent_id), do: id == agent_id

  @doc """
  Record the listener's state. Heard as `{:connection_status, id}`, not as a
  change: a change makes the holding gateway restart the listener.
  """
  def set_status(%Connection{} = connection, attrs) do
    case connection |> Connection.status_changeset(attrs) |> Repo.update() do
      {:ok, connection} = result ->
        Phoenix.PubSub.broadcast(
          Norns.PubSub,
          topic(connection.account_id),
          {:connection_status, connection.id}
        )

        result

      other ->
        other
    end
  end

  @doc "Every account's hosted connections of `connectors`: what the host holds."
  def list_hosted(connectors) do
    from(c in Connection,
      where: c.hosted == true and c.connector in ^connectors,
      order_by: c.id
    )
    |> Repo.all()
  end

  @doc "Enabled connections of the account a gateway serving `connectors` for `agents` may hold."
  def claimable(account_id, agents, connectors) do
    from(c in Connection,
      where:
        c.account_id == ^account_id and c.enabled == true and c.hosted == false and
          c.connector in ^connectors,
      order_by: c.id
    )
    |> Repo.all()
    |> Enum.filter(&Norns.Agents.subset?(agent_scope(&1), agents))
  end

  # -------------------------------------------------------------- bindings

  @doc """
  Every channel, in every live Agent of the account, that names the
  connection, in routing order (agent id, then channel order).
  """
  def bindings(%Connection{} = connection) do
    agents = Norns.Agents.list_agents(connection.account_id)
    routes = Enum.group_by(list_routes(connection), & &1.agent_id)

    for agent <- agents,
        bindable?(connection, agent.id),
        binding <-
          (for channel <- Definition.channels(agent.id),
               channel["connection"] == connection.name,
               do: %{agent: agent, channel: channel, route: nil}) ++
            for(route <- Map.get(routes, agent.id, []),
                do: %{agent: agent, channel: Route.as_channel(route), route: route}),
        do: binding
  end

  # ---------------------------------------------------------------- routes

  @doc "The routes made outside any definition for this connection, oldest first."
  def list_routes(%Connection{} = connection) do
    Repo.all(from(r in Route, where: r.connection_id == ^connection.id, order_by: r.id))
  end

  def get_route(%Connection{} = connection, id) do
    Repo.get_by(Route, id: id, connection_id: connection.id)
  end

  @doc """
  Send the connection's messages that fit `match` to a subagent. The Agent
  must be one that may use the connection, and the subagent one of its live
  subagents.
  """
  def create_route(%Connection{} = connection, %{} = attrs) do
    agent_id = to_int(attrs["agent_id"])
    subagent = attrs["subagent"]

    cond do
      is_nil(agent_id) or not bindable?(connection, agent_id) or
          is_nil(Norns.Agents.get_agent(connection.account_id, agent_id)) ->
        {:error, :agent}

      not live_subagent?(agent_id, subagent) ->
        {:error, :subagent}

      true ->
        %Route{}
        |> Route.changeset(%{
          "account_id" => connection.account_id,
          "connection_id" => connection.id,
          "agent_id" => agent_id,
          "subagent" => subagent,
          "match" => Map.get(attrs, "match") || %{},
          "conversation" => Map.get(attrs, "conversation") || "thread"
        })
        |> Repo.insert()
        |> tap_routes(connection)
    end
  end

  def delete_route(%Connection{} = connection, %Route{} = route) do
    route |> Repo.delete() |> tap_routes(connection)
  end

  @doc "What a route may send to: each Agent that may use the connection, with its live subagents."
  def route_targets(%Connection{} = connection, agents) do
    ids = for a <- agents, bindable?(connection, a.id), do: a.id

    subagents =
      from(s in Norns.Subagents.Subagent,
        where: s.agent_id in ^ids and is_nil(s.archived_at),
        order_by: [asc: s.name]
      )
      |> Repo.all()
      |> Enum.group_by(& &1.agent_id)

    for a <- agents, subs = Map.get(subagents, a.id), subs != nil, do: {a, subs}
  end

  defp tap_routes({:ok, _} = result, connection) do
    Phoenix.PubSub.broadcast(
      Norns.PubSub,
      topic(connection.account_id),
      {:connection_message, connection.id}
    )

    result
  end

  defp tap_routes(other, _connection), do: other

  defp live_subagent?(agent_id, name) when is_binary(name) do
    Repo.exists?(
      from(s in Norns.Subagents.Subagent,
        where: s.agent_id == ^agent_id and s.name == ^name and is_nil(s.archived_at)
      )
    )
  end

  defp live_subagent?(_agent_id, _name), do: false

  defp to_int(n) when is_integer(n), do: n

  defp to_int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp to_int(_), do: nil

  # -------------------------------------------------------------- messages

  def record_message(attrs) do
    case %Message{} |> Message.changeset(attrs) |> Repo.insert() do
      {:ok, message} ->
        broadcast_message(message)
        {:ok, message}

      other ->
        other
    end
  end

  def update_message(%Message{} = message, attrs) do
    case message |> Message.changeset(attrs) |> Repo.update() do
      {:ok, message} ->
        broadcast_message(message)
        {:ok, message}

      other ->
        other
    end
  end

  def get_message(connection_id, id),
    do: Repo.get_by(Message, id: id, connection_id: connection_id)

  def list_messages(connection_id, limit \\ 50) do
    Repo.all(
      from(m in Message,
        where: m.connection_id == ^connection_id,
        order_by: [desc: m.inserted_at, desc: m.id],
        limit: ^limit,
        preload: [:subagent, :agent]
      )
    )
  end

  @doc "Counts of inbound messages in the last day, by status."
  def recent_counts(connection_id) do
    since = DateTime.add(DateTime.utc_now(), -1, :day)

    Repo.all(
      from(m in Message,
        where:
          m.connection_id == ^connection_id and m.direction == "in" and m.inserted_at >= ^since,
        group_by: m.status,
        select: {m.status, count(m.id)}
      )
    )
    |> Map.new()
  end
end
