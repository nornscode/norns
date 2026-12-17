defmodule NornsWeb.AgentController do
  use NornsWeb, :controller

  alias Norns.Agents
  alias Norns.Agents.{Control, Definition, Grants}
  alias Norns.Subagents.Graph

  # index answers any api key with the agents it can see; create and delete
  # sit behind NornsWeb.Plugs.RequireAllAgents.

  # ?archived=true lists the archived ones instead.
  def index(conn, %{"archived" => archived}) when archived in ["true", "1"] do
    account = conn.assigns.current_account
    scope = NornsWeb.AgentScope.agents(conn)
    agents = account.id |> Agents.list_archived_agents() |> Enum.filter(&Agents.allowed?(scope, &1.id))
    json(conn, %{data: Enum.map(agents, &NornsWeb.JSON.agent/1)})
  end

  def index(conn, _params) do
    account = conn.assigns.current_account
    agents = Agents.list_agents(account.id, NornsWeb.AgentScope.agents(conn))
    json(conn, %{data: Enum.map(agents, &NornsWeb.JSON.agent/1)})
  end

  def create(conn, params) do
    account = conn.assigns.current_account

    case Agents.create_agent(account.id, Map.take(params, ["name", "slug", "workers", "definition_owner"])) do
      {:ok, agent} ->
        conn |> put_status(201) |> json(%{data: NornsWeb.JSON.agent(agent)})

      {:error, changeset} ->
        conn |> put_status(422) |> json(%{error: format_errors(changeset)})
    end
  end

  def show(conn, %{"agent" => ref}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      subagents = Norns.Subagents.list_subagents(conn.assigns.current_account.id, [agent.id])
      roles = subagents |> Graph.for_subagents() |> Graph.roles()

      json(conn, %{
        data:
          agent
          |> NornsWeb.JSON.agent()
          |> Map.put(:subagents, Enum.map(subagents, &NornsWeb.JSON.subagent(&1, roles[&1.id])))
      })
    end
  end

  # Pause: cancel what it is doing, hold what arrives. Any key that can
  # see the Agent may stop it.
  def pause(conn, %{"agent" => ref}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      {:ok, agent} = Control.pause(agent)
      json(conn, %{data: NornsWeb.JSON.agent(agent)})
    end
  end

  def resume(conn, %{"agent" => ref}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      {:ok, agent} = Control.resume(agent)
      json(conn, %{data: NornsWeb.JSON.agent(agent)})
    end
  end

  # Incoming: who may ask this Agent. Outgoing: whom it may ask. Its doors
  # come along, since only those can be granted.
  def grants(conn, %{"agent" => ref}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      json(conn, %{
        data: %{
          doors: Definition.doors(agent.id),
          incoming: Enum.map(Grants.list_incoming(agent), &NornsWeb.JSON.grant/1),
          outgoing: Enum.map(Grants.list_outgoing(agent), &NornsWeb.JSON.grant/1)
        }
      })
    end
  end

  # Let another Agent ask this one: {"from": slug, "door": name,
  # "expires_at": ISO 8601 (optional)}.
  def create_grant(conn, %{"agent" => ref} = params) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      attrs = %{expires_at: params["expires_at"], created_by: conn.assigns[:api_key_name] || "api"}

      case Grants.create(agent, params["from"], params["door"], attrs) do
        {:ok, grant} -> conn |> put_status(201) |> json(%{data: NornsWeb.JSON.grant(grant)})
        {:error, errors} -> conn |> put_status(422) |> json(%{error: errors})
      end
    end
  end

  def revoke_grant(conn, %{"agent" => ref, "id" => id}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      case Grants.revoke(agent, id) do
        {:ok, _} -> send_resp(conn, 204, "")
        {:error, _} -> conn |> put_status(404) |> json(%{error: "not found"})
      end
    end
  end

  # This UTC hour's and today's spend, with the caps.
  def spend(conn, %{"agent" => ref}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      windows =
        agent
        |> Control.usage(all: true)
        |> Map.new(fn u ->
          {u.window,
           %{
             spent_usd: u.spent |> Decimal.round(4) |> Decimal.to_string(:normal),
             cap_usd: u.cap && Decimal.to_string(u.cap, :normal),
             resets_at: u.resets_at,
             unpriced: Enum.map(u.unpriced, &Map.take(&1, [:model, :input_tokens, :output_tokens]))
           }}
        end)

      json(conn, %{data: Map.put(windows, :paused, Control.paused?(agent))})
    end
  end

  # Rename (name and/or slug), who serves it (`workers: "own" | "shared"`),
  # where its definition is edited (`definition_owner: "code" | "norns"`)
  # and spend caps (`spend_caps: {hourly_usd, daily_usd}`, null to remove
  # one).
  def update(conn, %{"agent" => ref} = params) do
    account_id = conn.assigns.current_account.id

    with {:ok, agent} <- update_caps(account_id, ref, params) do
      case Map.take(params, ["name", "slug", "workers", "definition_owner"]) do
        empty when empty == %{} -> json(conn, %{data: NornsWeb.JSON.agent(agent)})
        attrs -> rename(conn, account_id, ref, attrs)
      end
    else
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
      {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
    end
  end

  defp update_caps(account_id, ref, %{"spend_caps" => caps}) when is_map(caps) do
    attrs =
      Enum.reduce([{"hourly_usd", :hourly_cap_usd}, {"daily_usd", :daily_cap_usd}], %{}, fn {key, field}, acc ->
        if Map.has_key?(caps, key), do: Map.put(acc, field, caps[key]), else: acc
      end)

    case Agents.resolve(account_id, ref) do
      nil -> {:error, :not_found}
      agent -> agent |> Agents.Agent.caps_changeset(attrs) |> Norns.Repo.update()
    end
  end

  defp update_caps(account_id, ref, _params) do
    case Agents.resolve(account_id, ref) do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  defp rename(conn, account_id, ref, attrs) do
    case Agents.update_agent(account_id, ref, attrs) do
      {:ok, agent} -> json(conn, %{data: NornsWeb.JSON.agent(agent)})
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
      {:error, :default_agent} -> conn |> put_status(409) |> json(%{error: "the default agent keeps its slug"})
      {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
    end
  end

  # An agent that never held a subagent is deleted; one that did is
  # archived with its subagents, and its runs stay.
  def delete(conn, %{"agent" => ref} = params) do
    account = conn.assigns.current_account
    force = Map.get(params, "force") in [true, "true"]

    case Agents.delete_agent(account.id, ref, force: force) do
      {:ok, _} -> send_resp(conn, 204, "")
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
      {:error, :default_agent} -> conn |> put_status(409) |> json(%{error: "the default agent cannot be deleted"})
      {:error, :active_run} -> conn |> put_status(409) |> json(%{error: "a subagent has an active run — pass force=true to archive anyway"})
    end
  end

  # Restore an archived agent and the subagents archived with it.
  def restore(conn, %{"agent" => ref}) do
    case Agents.restore_agent(conn.assigns.current_account.id, ref) do
      {:ok, %{agent: agent, restored: restored, skipped: skipped}} ->
        json(conn, %{data: agent |> NornsWeb.JSON.agent() |> Map.merge(%{restored: restored, skipped: skipped})})

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "not found"})

      {:error, %Ecto.Changeset{} = cs} ->
        conn |> put_status(422) |> json(%{error: format_errors(cs)})
    end
  end

  def put_definition(conn, %{"agent" => ref} = params) do
    account = conn.assigns.current_account

    with {:ok, agent} <- agent_for_push(conn, ref, params),
         {:ok, agent} <- Agents.unarchive_agent(agent) do
      case Definition.push(account.id, agent, Map.take(params, ["subagents", "channels", "doors"]), source: push_source(params)) do
        {:ok, %{skipped: reason} = result} ->
          json(conn, %{
            data: %{
              agent: NornsWeb.JSON.agent(agent),
              version: result.version,
              changed: false,
              skipped: reason,
              summary: "skipped: " <> reason
            }
          })

        {:ok, result} ->
          roles = result.subagents |> Graph.for_subagents() |> Graph.roles()

          json(conn, %{
            data: %{
              agent: NornsWeb.JSON.agent(agent),
              version: result.version,
              changed: result.changed,
              diff: result.diff,
              summary: Definition.summarize(result.diff),
              kept: result.kept,
              subagents: Enum.map(result.subagents, &NornsWeb.JSON.subagent(&1, roles[&1.id]))
            }
          })

        {:error, errors} ->
          conn |> put_status(422) |> json(%{error: errors})
      end
    else
      {:error, %Ecto.Changeset{} = cs} -> conn |> put_status(422) |> json(%{error: format_errors(cs)})
      other -> other
    end
  end

  def show_definition(conn, %{"agent" => ref}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      case Definition.latest(agent.id) do
        nil -> conn |> put_status(404) |> json(%{error: "this agent has no definition yet"})
        version -> json(conn, %{data: version_json(version, true)})
      end
    end
  end

  def versions(conn, %{"agent" => ref}) do
    with {:ok, agent} <- fetch_agent(conn, ref) do
      json(conn, %{data: Enum.map(Definition.list_versions(agent.id), &version_json(&1, false))})
    end
  end

  defp version_json(version, with_definition?) do
    base = %{number: version.number, diff: version.diff, summary: Definition.summarize(version.diff), inserted_at: version.inserted_at}
    if with_definition?, do: Map.put(base, :definition, version.definition), else: base
  end

  defp fetch_agent(conn, ref) do
    account_id = conn.assigns.current_account.id

    with %Agents.Agent{} = agent <- Agents.resolve(account_id, ref),
         true <- Agents.allowed?(NornsWeb.AgentScope.agents(conn), agent.id) do
      {:ok, agent}
    else
      _ -> conn |> put_status(404) |> json(%{error: "not found"})
    end
  end

  # A push names its agent by slug. A key over every agent may push to one
  # that doesn't exist yet: that creates it, so a new app is one call.
  # Who is pushing: "code" (an app, the default) or "norns" (MCP sets it).
  defp push_source(%{"source" => "norns"}), do: "norns"
  defp push_source(_params), do: "code"

  defp agent_for_push(conn, ref, params) do
    account_id = conn.assigns.current_account.id

    case {Agents.resolve(account_id, ref), NornsWeb.AgentScope.agents(conn)} do
      {nil, :all} ->
        attrs = %{"slug" => ref, "name" => Map.get(params, "name") || ref, "definition_owner" => push_source(params)}

        case Agents.create_agent(account_id, attrs) do
          {:ok, agent} -> {:ok, agent}
          {:error, cs} -> conn |> put_status(422) |> json(%{error: format_errors(cs)})
        end

      _ ->
        fetch_agent(conn, ref)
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
