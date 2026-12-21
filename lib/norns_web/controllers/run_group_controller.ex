defmodule NornsWeb.RunGroupController do
  @moduledoc """
  Run groups (`Norns.Runs.Groups`) under an Agent: a set of runs listed,
  capped and cancelled together. A run joins a group when its message names
  it (`POST /subagents/:id/messages` with `group_id`); its children join too.

      GET   /api/v2/agents/:agent/groups             ?status=open|closed|over_budget|cancelled
      POST  /api/v2/agents/:agent/groups             {name, budget_usd, metadata}
      GET   /api/v2/agents/:agent/groups/:id         the group, its spend and its runs by status
      PATCH /api/v2/agents/:agent/groups/:id         {name, budget_usd, metadata}
      GET   /api/v2/agents/:agent/groups/:id/runs    ?status=, ?limit= (default 100, at most 500)
      POST  /api/v2/agents/:agent/groups/:id/close   no new runs; runs under way finish
      POST  /api/v2/agents/:agent/groups/:id/cancel  no new runs; runs under way are cancelled
  """
  use NornsWeb, :controller

  alias Norns.Agents
  alias Norns.Runs.{Group, Groups}

  def index(conn, %{"agent" => ref} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      opts = if params["status"] in Group.statuses(), do: [status: params["status"]], else: []
      json(conn, %{data: Enum.map(Groups.list_groups(agent.account_id, agent.id, opts), &NornsWeb.JSON.run_group/1)})
    end
  end

  def create(conn, %{"agent" => ref} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      case Groups.create_group(agent, Map.take(params, ["name", "budget_usd", "metadata"]), by(conn)) do
        {:ok, group} -> conn |> put_status(201) |> json(%{data: NornsWeb.JSON.run_group(group, detail: true)})
        {:error, cs} -> unprocessable(conn, cs)
      end
    end
  end

  def show(conn, %{"agent" => ref, "id" => id}) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, group} <- fetch_group(conn, agent, id) do
      json(conn, %{data: NornsWeb.JSON.run_group(group, detail: true)})
    end
  end

  def update(conn, %{"agent" => ref, "id" => id} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, group} <- fetch_group(conn, agent, id) do
      case Groups.update_group(group, Map.drop(params, ["agent", "id"])) do
        {:ok, group} -> json(conn, %{data: NornsWeb.JSON.run_group(group, detail: true)})
        {:error, cs} -> unprocessable(conn, cs)
      end
    end
  end

  def runs(conn, %{"agent" => ref, "id" => id} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, group} <- fetch_group(conn, agent, id) do
      limit =
        case Integer.parse(to_string(params["limit"] || "100")) do
          {n, ""} when n > 0 -> min(n, 500)
          _ -> 100
        end

      opts = [limit: limit] ++ if(is_binary(params["status"]), do: [status: params["status"]], else: [])
      json(conn, %{data: Enum.map(Groups.runs(group, opts), &NornsWeb.JSON.run/1)})
    end
  end

  def close(conn, %{"agent" => ref, "id" => id}) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, group} <- fetch_group(conn, agent, id),
         {:ok, group} <- Groups.close(group) do
      json(conn, %{data: NornsWeb.JSON.run_group(group, detail: true)})
    end
  end

  def cancel(conn, %{"agent" => ref, "id" => id}) do
    with {:ok, agent} <- fetch_agent(conn, ref),
         {:ok, group} <- fetch_group(conn, agent, id),
         {:ok, group} <- Groups.cancel(group) do
      json(conn, %{data: NornsWeb.JSON.run_group(group, detail: true)})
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

  defp fetch_group(conn, agent, id) do
    with {n, ""} <- Integer.parse(to_string(id)),
         %Group{agent_id: agent_id} = group when agent_id == agent.id <- Groups.get_group(agent.account_id, n) do
      {:ok, group}
    else
      _ -> not_found(conn)
    end
  end

  defp by(conn), do: conn.assigns[:api_key_name] || "api"

  defp unprocessable(conn, cs), do: conn |> put_status(422) |> json(%{error: Norns.Goals.changeset_message(cs)})

  defp not_found(conn), do: conn |> put_status(404) |> json(%{error: "not found"})
end
