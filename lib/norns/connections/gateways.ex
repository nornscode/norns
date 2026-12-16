defmodule Norns.Connections.Gateways do
  @moduledoc """
  Which gateway holds which connection.

  A gateway is a worker that joins with `connectors` (names, or maps with a
  name, title and fields for connectors of its own). Its channel process
  registers under the account in `Norns.ConnectorGateways`, so the
  Connections page can list what is served, then claims each connection it
  may hold: enabled, of a connector it serves, within its agent scope
  (`Norns.Connections.claimable/3`). A claim is a unique registration in
  `Norns.ConnectionOwners`, so one gateway holds a connection at a time;
  when it leaves, the others hear `:connections_released` and claim again.

  The claiming runs in the worker channel process (`NornsWeb.WorkerChannel`),
  since a registry entry belongs to the process that makes it.
  """

  @doc "Register the calling process as a gateway of `account_id`."
  def register(account_id, info) do
    Registry.register(Norns.ConnectorGateways, account_id, info)
  end

  @doc "Claim `connection_id` for the calling process. `:ok` or `:taken`."
  def claim(connection_id, worker_id) do
    case Registry.register(Norns.ConnectionOwners, connection_id, worker_id) do
      {:ok, _} -> :ok
      {:error, {:already_registered, pid}} when pid == self() -> :ok
      {:error, _} -> :taken
    end
  end

  def release(connection_id), do: Registry.unregister(Norns.ConnectionOwners, connection_id)

  @doc "The process holding `connection_id`."
  def owner(connection_id) do
    case Registry.lookup(Norns.ConnectionOwners, connection_id) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
  end

  @doc "The worker id holding `connection_id`, or nil."
  def owner_worker(connection_id) do
    case Registry.lookup(Norns.ConnectionOwners, connection_id) do
      [{_pid, worker_id}] -> worker_id
      [] -> nil
    end
  end

  def owns?(connection_id), do: owner(connection_id) == {:ok, self()}

  @doc "The connectors the account's live gateways declare, as maps with a name."
  def declared(account_id) do
    Norns.ConnectorGateways
    |> Registry.lookup(account_id)
    |> Enum.flat_map(fn {_pid, info} -> info.connectors end)
    |> Enum.uniq_by(& &1["name"])
  end

  @doc "The account's live gateways serving `connector`: worker id and agent scope."
  def serving(account_id, connector) do
    Norns.ConnectorGateways
    |> Registry.lookup(account_id)
    |> Enum.map(fn {_pid, info} -> info end)
    |> Enum.filter(fn info -> Enum.any?(info.connectors, &(&1["name"] == connector)) end)
    |> Enum.map(&Map.take(&1, [:worker_id, :agents]))
  end

  @doc """
  Why no gateway holds `connection`, in a sentence, or nil when one does.
  `slugs` maps agent ids to slugs, for naming a gateway's scope.
  """
  def unheld_reason(connection, slugs \\ %{}) do
    cond do
      owner_worker(connection.id) ->
        nil

      not connection.enabled ->
        "It is paused."

      connection.hosted ->
        "#{Norns.Connections.Host.title() || "The host"} hasn't started it."

      true ->
        case serving(connection.account_id, connection.connector) do
          [] ->
            "No connected worker serves the #{connection.connector} connector."

          gateways ->
            scope = Norns.Connections.agent_scope(connection)

            if Enum.any?(gateways, &Norns.Agents.subset?(scope, &1.agents)) do
              "A gateway may hold it and is starting it."
            else
              names = Enum.map_join(gateways, ", ", &gateway_name(&1, slugs))

              needs =
                if scope == :all,
                  do:
                    "it is open to any Agent, so only a gateway whose key covers every Agent may hold it",
                  else: "none of their keys covers #{slugs[connection.agent_id] || "its Agent"}"

              "#{names} serve#{if length(gateways) == 1, do: "s"} #{connection.connector}, but #{needs}."
            end
        end
    end
  end

  defp gateway_name(%{worker_id: id, agents: :all}, _slugs), do: "#{id} (every Agent)"

  defp gateway_name(%{worker_id: id, agents: agents}, slugs),
    do: "#{id} (#{Enum.map_join(agents, ", ", &(slugs[&1] || &1))})"

  @doc "Tell an account's gateways that connections were let go, so they claim again."
  def broadcast_released(account_id) do
    Phoenix.PubSub.broadcast(
      Norns.PubSub,
      Norns.Connections.topic(account_id),
      :connections_released
    )
  end

  @doc """
  Parse a join's `connectors`: names, or maps with a `name` and optionally
  `title`, `summary`, `needs`, `secrets` and `config` (field names).
  """
  def parse_connectors(nil), do: {:ok, []}

  def parse_connectors(list) when is_list(list) do
    parsed =
      Enum.map(list, fn
        name when is_binary(name) ->
          %{"name" => name}

        %{"name" => name} = spec when is_binary(name) ->
          Map.take(spec, ~w(name title summary needs secrets config listens))

        _ ->
          nil
      end)

    if Enum.all?(parsed, &(&1 && Regex.match?(~r/\A[a-z0-9][a-z0-9_.-]{0,62}\z/, &1["name"]))),
      do: {:ok, Enum.uniq_by(parsed, & &1["name"])},
      else: {:error, :invalid_connectors}
  end

  def parse_connectors(_), do: {:error, :invalid_connectors}
end
