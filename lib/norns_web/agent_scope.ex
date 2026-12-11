defmodule NornsWeb.AgentScope do
  @moduledoc """
  The agent scope of a request (`NornsWeb.Plugs.Auth` assigns it), and the
  agent a new subagent or run webhook lands in.
  """

  alias Norns.Agents

  @doc "The request's agent scope: `:all` or a list of agent ids."
  def agents(%Plug.Conn{assigns: assigns}), do: Map.get(assigns, :agents, :all)

  @doc """
  Whether a create may point at `subagent_id`. A key over all agents is left
  to the changeset's own account check, as before agents; a narrower key
  must name a subagent of its agents.
  """
  def subagent_allowed?(conn, subagent_id) do
    case agents(conn) do
      :all -> true
      scope -> Norns.Subagents.subagent_in_scope?(conn.assigns.current_account.id, subagent_id, scope)
    end
  end

  @doc """
  The agent a create lands in, from the `agent` param (an id or a slug) or
  `agent_id`. Left out: the account's default agent for a key over all
  agents, the one agent of a key over one. A key over several must name one.

  `{:ok, agent}` or `{:error, message}`. An agent outside the key's scope is
  reported as not found.
  """
  def agent_for_create(conn, params) do
    account_id = conn.assigns.current_account.id
    scope = agents(conn)

    case Map.get(params, "agent") || Map.get(params, "agent_id") do
      ref when ref in [nil, ""] ->
        case scope do
          :all -> {:ok, Agents.default_agent!(account_id)}
          [id] -> found(Agents.get_agent(account_id, id))
          _ -> {:error, "is required: this key covers several agents"}
        end

      ref ->
        with %Agents.Agent{} = agent <- Agents.resolve(account_id, ref),
             true <- Agents.allowed?(scope, agent.id) do
          {:ok, agent}
        else
          _ -> {:error, "not found"}
        end
    end
  end

  @doc """
  The request's scope narrowed by an `agent` query param (an id or a slug),
  for list endpoints. `{:ok, scope}`, or `{:error, "agent not found"}` for an
  agent outside the key's scope.
  """
  def narrowed(conn, params) do
    scope = agents(conn)

    case Map.get(params, "agent") do
      ref when ref in [nil, ""] ->
        {:ok, scope}

      ref ->
        with %Agents.Agent{} = agent <- Agents.resolve(conn.assigns.current_account.id, ref),
             true <- Agents.allowed?(scope, agent.id) do
          {:ok, [agent.id]}
        else
          _ -> {:error, "agent not found"}
        end
    end
  end

  defp found(%Agents.Agent{} = agent), do: {:ok, agent}
  defp found(nil), do: {:error, "not found"}
end
