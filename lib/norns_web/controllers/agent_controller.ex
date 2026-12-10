defmodule NornsWeb.AgentController do
  use NornsWeb, :controller

  alias Norns.{Agents, Runs}
  alias Norns.Agents.{Graph, Process, Registry}
  alias NornsWeb.RealmScope

  def index(conn, _params) do
    tenant = conn.assigns.current_tenant
    agents = Agents.list_agents(tenant.id, RealmScope.realms(conn))
    roles = agents |> Graph.for_agents() |> Graph.roles()
    json(conn, %{data: Enum.map(agents, &NornsWeb.JSON.agent(&1, roles[&1.id]))})
  end

  def create(conn, params) do
    tenant = conn.assigns.current_tenant

    case RealmScope.realm_for_create(conn, params) do
      {:ok, realm} ->
        attrs = params |> Map.drop(["realm"]) |> Map.merge(%{"tenant_id" => tenant.id, "realm_id" => realm.id})

        case Agents.create_agent(attrs) do
          {:ok, agent} ->
            conn |> put_status(201) |> json(%{data: agent_json(agent)})

          {:error, changeset} ->
            conn |> put_status(422) |> json(%{error: format_errors(changeset)})
        end

      {:error, message} ->
        conn |> put_status(422) |> json(%{error: %{realm: [message]}})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, agent} <- fetch_agent(conn, id) do
      json(conn, %{data: agent_json(agent)})
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, agent} <- fetch_agent(conn, id) do
      # An agent stays in its realm: its runs are already there.
      attrs = Map.drop(params, ["id", "tenant_id", "realm_id", "realm"])

      case Agents.update_agent(agent, attrs) do
        {:ok, agent} ->
          json(conn, %{data: agent_json(agent)})

        {:error, changeset} ->
          conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    end
  end

  @doc """
  Archive an agent. The runs stay — this retires the definition, it does not
  erase the history.
  """
  def delete(conn, %{"id" => id} = params) do
    tenant = conn.assigns.current_tenant
    force = Map.get(params, "force") in [true, "true"]

    with {:ok, agent} <- fetch_agent(conn, id) do
      case Agents.archive(tenant.id, agent.id, force: force) do
        :ok ->
          send_resp(conn, 204, "")

        {:error, :active_run} ->
          conn
          |> put_status(409)
          |> json(%{error: "agent has an active run — pass force=true to archive anyway"})

        {:error, _} ->
          conn |> put_status(404) |> json(%{error: "not found"})
      end
    end
  end

  def status(conn, %{"agent_id" => agent_id}) do
    tenant = conn.assigns.current_tenant

    with {:ok, agent} <- fetch_agent(conn, agent_id) do
      case Registry.lookup(tenant.id, agent.id) do
        {:ok, pid} ->
          state = Process.get_state(pid)
          json(conn, %{data: state})

        :error ->
          json(conn, %{data: %{status: :stopped, agent_id: agent.id}})
      end
    end
  end

  def send_message(conn, %{"agent_id" => agent_id, "content" => content} = params) do
    tenant = conn.assigns.current_tenant
    conversation_key = Map.get(params, "conversation_key")
    context = Map.get(params, "context")
    opts = if is_binary(conversation_key) and conversation_key != "", do: [conversation_key: conversation_key], else: []
    opts = if is_map(context), do: Keyword.put(opts, :context, context), else: opts
    opts = if Map.get(params, "interject") == true, do: Keyword.put(opts, :interject, true), else: opts

    with {:ok, agent} <- fetch_agent(conn, agent_id),
         {:ok, opts} <- put_gard_opt(opts, agent, Map.get(params, "gard_id")),
         {:ok, origin} <- origin(conn, agent, params) do
      case Registry.send_message(tenant.id, agent.id, content, Keyword.put(opts, :origin, origin)) do
        {:ok, run_id} -> conn |> put_status(202) |> json(%{status: "accepted", run_id: run_id})
        {:error, :busy} -> conn |> put_status(409) |> json(%{error: "agent is busy"})
        {:error, reason} -> conn |> put_status(500) |> json(%{error: inspect(reason)})
      end
    else
      {:error, :origin_run_not_found} ->
        conn |> put_status(422) |> json(%{error: %{origin_run_id: ["is not a run of this agent's realm"]}})

      other ->
        other
    end
  end

  def send_message(conn, %{"agent_id" => _}) do
    conn |> put_status(422) |> json(%{error: "missing required field: content"})
  end

  # A gard id from another tenant or realm (or a typo) would create a run no
  # worker can ever serve — reject it as not-found rather than letting it
  # queue to timeout.
  defp agent_json(agent) do
    role = agent |> Graph.for_agent() |> Graph.roles() |> Map.get(agent.id)
    NornsWeb.JSON.agent(agent, role)
  end

  # Who started the run: the calling key, the caller's own label for where the
  # message came from (`source`, e.g. "signal"), and, when a tool of another
  # run made the call, that run. The run must be in the target's realm:
  # launches can't cross realms, and neither can this.
  defp origin(conn, agent, params) do
    base = %{"kind" => "api", "api_key" => conn.assigns[:api_key_name]}

    base =
      case Map.get(params, "source") do
        source when is_binary(source) and source != "" -> Map.put(base, "source", String.slice(source, 0, 64))
        _ -> base
      end

    case Map.get(params, "origin_run_id") do
      nil ->
        {:ok, base}

      run_id ->
        case Runs.fetch_run(agent.tenant_id, run_id) do
          {:ok, %{realm_id: realm_id, id: id}} when realm_id == agent.realm_id ->
            {:ok, Map.merge(base, %{"kind" => "run", "run_id" => id})}

          _ ->
            {:error, :origin_run_not_found}
        end
    end
  end

  defp put_gard_opt(opts, _agent, nil), do: {:ok, opts}

  defp put_gard_opt(opts, agent, gard_id) do
    case Norns.Gards.get_gard_for_realm(agent.tenant_id, gard_id, agent.realm_id) do
      nil -> {:error, :not_found}
      gard -> {:ok, Keyword.put(opts, :gard_id, gard.id)}
    end
  end

  def runs(conn, %{"agent_id" => agent_id}) do
    with {:ok, agent} <- fetch_agent(conn, agent_id) do
      runs = Runs.list_runs(agent.id)
      json(conn, %{data: Enum.map(runs, &NornsWeb.JSON.run/1)})
    end
  end

  defp fetch_agent(conn, id) do
    Agents.fetch_agent(conn.assigns.current_tenant.id, id, RealmScope.realms(conn))
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  # Override action/2 to handle {:error, :not_found} from with clauses
  def action(conn, _) do
    args = [conn, conn.params]

    case apply(__MODULE__, action_name(conn), args) do
      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "not found"})

      conn ->
        conn
    end
  end
end
