defmodule Norns.Connections.Route do
  @moduledoc """
  A route made on the dashboard (or the API): messages on a connection that
  fit `match` go to one subagent of one Agent. It works like a channel in an
  Agent's definition, but lives outside it, so a code push neither needs it
  nor removes it. `match` takes the same rules as a channel's.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @conversations ~w(thread chat sender)

  schema "connection_routes" do
    field(:subagent, :string)
    field(:match, :map, default: %{})
    field(:conversation, :string, default: "thread")

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:connection, Norns.Connections.Connection)
    belongs_to(:agent, Norns.Agents.Agent)

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(route, attrs) do
    route
    |> cast(attrs, [:account_id, :connection_id, :agent_id, :subagent, :match, :conversation])
    |> validate_required([:account_id, :connection_id, :agent_id, :subagent])
    |> validate_inclusion(:conversation, @conversations)
    |> update_change(:match, &clean_match/1)
    |> validate_change(:match, fn :match, match ->
      if is_map(match), do: [], else: [match: "must be an object"]
    end)
  end

  @doc "Keep only the rules a channel's `match` understands, in their shapes."
  def clean_match(match) when is_map(match) do
    Enum.reduce(match, %{}, fn
      {"dm", v}, acc when is_boolean(v) -> Map.put(acc, "dm", v)
      {"mention", true}, acc -> Map.put(acc, "mention", true)
      {k, v}, acc when k in ["chats", "senders"] -> put_list(acc, k, v)
      _, acc -> acc
    end)
  end

  def clean_match(other), do: other

  defp put_list(acc, key, value) do
    list =
      value
      |> List.wrap()
      |> Enum.flat_map(fn
        s when is_binary(s) -> String.split(s, ",")
        _ -> []
      end)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if list == [], do: acc, else: Map.put(acc, key, list)
  end

  @doc "The route in a channel's shape, for the router."
  def as_channel(%__MODULE__{} = route) do
    %{
      "name" => "route-#{route.id}",
      "subagent" => route.subagent,
      "to" => [route.subagent],
      "match" => route.match || %{},
      "conversation" => route.conversation
    }
  end
end
