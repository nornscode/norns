defmodule NornsWeb.GoalController do
  @moduledoc """
  Goals (`Norns.Goals`) under an Agent: what one of its subagents works
  toward over many runs.

      GET   /api/v2/agents/:agent/goals              ?status=active|paused|done|abandoned|missed
      POST  /api/v2/agents/:agent/goals              {subagent, title, target, done_when, metric, deadline, budget_usd, status_note, milestones}
      GET   /api/v2/agents/:agent/goals/:id          the goal, its spend and its latest entries
      PATCH /api/v2/agents/:agent/goals/:id          any field, status, add_milestones, drop_milestones
      GET   /api/v2/agents/:agent/goals/:id/entries  its log, newest first (?kind=, ?limit=, ?before_id=)
      POST  /api/v2/agents/:agent/goals/:id/milestones/:milestone_id/decide  {approve: true|false, note}
  """
  use NornsWeb, :controller

  alias Norns.{Agents, Goals, Subagents}
  alias Norns.Goals.Goal

  def index(conn, %{"agent" => ref} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      goals = Goals.list_goals(agent.account_id, agent_id: agent.id, status: blank(params["status"]))
      json(conn, %{data: Enum.map(goals, &NornsWeb.JSON.goal/1)})
    end
  end

  def create(conn, %{"agent" => ref} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, subagent} <- fetch_subagent(conn, agent, params["subagent"]) do
      case Goals.create_goal(agent.account_id, subagent, Map.drop(params, ["agent", "subagent"]), by(conn)) do
        {:ok, goal} -> conn |> put_status(201) |> json(%{data: NornsWeb.JSON.goal(goal, detail: true)})
        {:error, reason} -> unprocessable(conn, reason)
      end
    end
  end

  def show(conn, %{"agent" => ref, "id" => id}) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, goal} <- fetch_goal(conn, agent, id) do
      json(conn, %{data: NornsWeb.JSON.goal(goal, detail: true)})
    end
  end

  def update(conn, %{"agent" => ref, "id" => id} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, goal} <- fetch_goal(conn, agent, id) do
      case Goals.update_goal(goal, Map.drop(params, ["agent", "id"]), by(conn)) do
        {:ok, goal} -> json(conn, %{data: NornsWeb.JSON.goal(goal, detail: true)})
        {:error, reason} -> unprocessable(conn, reason)
      end
    end
  end

  def entries(conn, %{"agent" => ref, "id" => id} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, goal} <- fetch_goal(conn, agent, id) do
      opts =
        [kind: blank(params["kind"]), before_id: int(params["before_id"]), limit: min(int(params["limit"]) || 100, 500)]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      json(conn, %{data: Enum.map(Goals.entries(goal, opts), &Goals.describe_entry/1)})
    end
  end

  # A person approves a milestone awaiting approval, or sends it back.
  def decide(conn, %{"agent" => ref, "id" => id, "milestone_id" => mid} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, goal} <- fetch_goal(conn, agent, id) do
      approve? = params["approve"] in [true, "true"]

      case Goals.decide_milestone(goal, mid, approve?, by(conn), params["note"]) do
        {:ok, goal} -> json(conn, %{data: NornsWeb.JSON.goal(goal, detail: true)})
        {:error, reason} -> unprocessable(conn, reason)
      end
    end
  end

  defp fetch_agent(conn, ref) do
    with %Agents.Agent{} = agent <- Agents.resolve(conn.assigns.current_account.id, ref),
         true <- Agents.allowed?(NornsWeb.AgentScope.agents(conn), agent.id) do
      {:ok, agent}
    else
      _ -> not_found(conn)
    end
  end

  defp fetch_goal(conn, agent, id) do
    with {n, ""} <- Integer.parse(to_string(id)),
         %Goal{agent_id: agent_id} = goal when agent_id == agent.id <- Goals.get_goal(agent.account_id, n) do
      {:ok, goal}
    else
      _ -> not_found(conn)
    end
  end

  # By name or id, and only a subagent of this Agent.
  defp fetch_subagent(conn, agent, ref) when is_binary(ref) or is_integer(ref) do
    found =
      case Integer.parse(to_string(ref)) do
        {n, ""} ->
          case Subagents.fetch_subagent(agent.account_id, n, [agent.id]) do
            {:ok, s} -> s
            _ -> nil
          end

        _ ->
          Subagents.get_subagent_by_name(agent.account_id, ref, [agent.id])
      end

    case found do
      %{archived_at: nil} = subagent -> {:ok, subagent}
      _ -> unprocessable(conn, "subagent #{inspect(ref)} not found in this agent")
    end
  end

  defp fetch_subagent(conn, _agent, _), do: unprocessable(conn, "subagent is required: the one that works on the goal")

  defp by(conn), do: conn.assigns[:api_key_name] || "api"

  defp unprocessable(conn, %Ecto.Changeset{} = cs), do: unprocessable(conn, Goals.changeset_message(cs))
  defp unprocessable(conn, reason), do: conn |> put_status(422) |> json(%{error: reason})

  defp not_found(conn), do: conn |> put_status(404) |> json(%{error: "not found"})

  defp blank(nil), do: nil
  defp blank(""), do: nil
  defp blank(s), do: if(String.contains?(s, ","), do: String.split(s, ","), else: s)

  defp int(nil), do: nil
  defp int(n) when is_integer(n), do: n

  defp int(s) do
    case Integer.parse(to_string(s)) do
      {n, ""} -> n
      _ -> nil
    end
  end
end
