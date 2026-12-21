defmodule Norns.Agents.Grants do
  @moduledoc """
  Who may ask whom. A grant lets one Agent ask another at one of the
  target's declared doors (`doors` in its definition, `Norns.Agents.Definition`),
  through the `ask_agent` built-in.

  The target decides: a grant is created and revoked with a key that can see
  the target Agent, or on its dashboard page. Without a grant an ask fails at
  once as `no_grant` and nothing reaches the target. Grants are within one
  account for now.

  The door `"events"` is every Agent's without declaring it: a grant at it
  lets `from` subscribe to the events `to` publishes (`Norns.Events`), and
  asks nothing.

  A grant says who may ask and where. What the door answers is up to the door
  subagent's own tools and caller rules: its run's caller is the asking
  subagent (kind `agent`, via `ask`), acting for whoever the asking run acted
  for.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Agents
  alias Norns.Agents.{Agent, Definition, Grant}

  @events_door "events"

  @doc "The door a grant names to let an Agent subscribe to another's events."
  def events_door, do: @events_door

  @doc "Whether Agent `subscriber_id` holds a live grant to receive the events Agent `publisher_id` publishes."
  def events_granted?(publisher_id, subscriber_id, now \\ DateTime.utc_now()) do
    from(g in Grant, where: g.to_agent_id == ^publisher_id and g.from_agent_id == ^subscriber_id and g.door == @events_door)
    |> Repo.all()
    |> Enum.any?(&(not Grant.expired?(&1, now)))
  end

  @doc "Grants that let other Agents ask `agent`, with `from_agent` loaded."
  def list_incoming(%Agent{id: id}) do
    Repo.all(from g in Grant, where: g.to_agent_id == ^id, order_by: [asc: g.id], preload: [:from_agent])
  end

  @doc "Grants that let `agent` ask others, with `to_agent` loaded."
  def list_outgoing(%Agent{id: id}) do
    Repo.all(from g in Grant, where: g.from_agent_id == ^id, order_by: [asc: g.id], preload: [:to_agent])
  end

  @doc """
  Let `from` (an Agent, or its id or slug) ask `to` at `door`. The door must be
  one `to`'s latest definition declares. `attrs` may carry `expires_at` and
  `created_by` (a label for who made it).
  """
  def create(%Agent{} = to, from, door, attrs \\ %{}) do
    from_agent = resolve_from(to.account_id, from)
    doors = Definition.doors(to.id) |> Enum.map(& &1["name"])
    expires_at = parse_time(attrs[:expires_at] || attrs["expires_at"])

    cond do
      expires_at == :error ->
        {:error, %{expires_at: ["must be an ISO 8601 date and time"]}}

      is_nil(from_agent) ->
        {:error, %{from: ["no agent named #{inspect(from)} in this account"]}}

      from_agent.id == to.id ->
        {:error, %{from: ["an agent can't be granted access to itself"]}}

      not is_binary(door) or (door not in doors and door != @events_door) ->
        hint = if doors == [], do: "it declares none (\"events\" lets it subscribe to its events)", else: "it declares #{Enum.join(doors, ", ")}, and \"events\""
        {:error, %{door: ["#{inspect(door)} is not a door of #{to.slug}; #{hint}"]}}

      true ->
        %Grant{}
        |> Grant.changeset(%{
          account_id: to.account_id,
          from_agent_id: from_agent.id,
          to_agent_id: to.id,
          door: door,
          created_by: attrs[:created_by] || attrs["created_by"],
          expires_at: expires_at
        })
        |> Repo.insert()
        |> case do
          {:ok, grant} -> {:ok, Repo.preload(grant, [:from_agent, :to_agent])}
          {:error, cs} -> {:error, Ecto.Changeset.traverse_errors(cs, fn {msg, _} -> msg end)}
        end
    end
  end

  @doc "Revoke grant `id` on `to`. `{:error, :not_found}` for one that isn't `to`'s."
  def revoke(%Agent{id: to_id}, id) do
    with {id, ""} <- Integer.parse(to_string(id)),
         %Grant{} = grant <- Repo.get_by(Grant, id: id, to_agent_id: to_id) do
      Repo.delete(grant)
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Resolve an ask from Agent `from_agent_id` to the Agent with slug `to_slug`,
  at `door` (nil: the only door it is granted). `{:ok, %{agent, door,
  subagent, grant}}`; `{:error, :no_grant}` when anything is missing (an
  unknown or archived Agent reads the same, so an asker can't probe what
  exists); `{:error, {:door_required, doors}}` when several doors are granted
  and none was named.
  """
  def resolve(account_id, from_agent_id, to_slug, door, now \\ DateTime.utc_now()) do
    with %Agent{archived_at: nil} = to <- to_slug && Agents.get_agent_by_slug(account_id, to_slug),
         grants when grants != [] <- live_grants(to.id, from_agent_id, now),
         {:ok, grant} <- pick(grants, door),
         %{"subagent" => name} <- Enum.find(Definition.doors(to.id), &(&1["name"] == grant.door)),
         %{} = subagent <- Norns.Subagents.get_subagent_by_name(account_id, name, [to.id]) do
      {:ok, %{agent: to, door: grant.door, subagent: subagent, grant: grant}}
    else
      {:error, {:door_required, _}} = error -> error
      _ -> {:error, :no_grant}
    end
  end

  defp live_grants(to_id, from_id, now) do
    Repo.all(from g in Grant, where: g.to_agent_id == ^to_id and g.from_agent_id == ^from_id and g.door != @events_door, order_by: g.door)
    |> Enum.reject(&Grant.expired?(&1, now))
  end

  defp pick([only], nil), do: {:ok, only}
  defp pick(grants, nil), do: {:error, {:door_required, Enum.map(grants, & &1.door)}}

  defp pick(grants, door) do
    case Enum.find(grants, &(&1.door == door)) do
      nil -> :no_grant
      grant -> {:ok, grant}
    end
  end

  defp resolve_from(account_id, %Agent{account_id: account_id} = agent), do: agent
  defp resolve_from(_account_id, %Agent{}), do: nil
  defp resolve_from(account_id, ref) when is_binary(ref) or is_integer(ref), do: Agents.resolve(account_id, ref)
  defp resolve_from(_account_id, _ref), do: nil

  defp parse_time(nil), do: nil
  defp parse_time(""), do: nil
  defp parse_time(%DateTime{} = dt), do: dt

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _} -> dt
      _ -> :error
    end
  end

  defp parse_time(_), do: :error
end
