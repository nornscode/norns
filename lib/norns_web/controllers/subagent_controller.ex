defmodule NornsWeb.SubagentController do
  use NornsWeb, :controller

  alias Norns.{Subagents, Runs}
  alias Norns.Subagents.{Graph, Process, Registry}
  alias NornsWeb.AgentScope

  def index(conn, params) do
    account = conn.assigns.current_account

    case AgentScope.narrowed(conn, params) do
      {:ok, scope} ->
        subagents = Subagents.list_subagents(account.id, scope)
        roles = subagents |> Graph.for_subagents() |> Graph.roles()
        json(conn, %{data: Enum.map(subagents, &NornsWeb.JSON.subagent(&1, roles[&1.id]))})

      {:error, message} ->
        conn |> put_status(404) |> json(%{error: message})
    end
  end

  def create(conn, params) do
    account = conn.assigns.current_account

    case AgentScope.agent_for_create(conn, params) do
      {:ok, agent} ->
        attrs = params |> Map.drop(["agent"]) |> Map.merge(%{"account_id" => account.id, "agent_id" => agent.id})

        case Subagents.create_subagent(attrs) do
          {:ok, subagent} ->
            conn |> put_status(201) |> json(%{data: subagent_json(subagent)})

          {:error, changeset} ->
            conn |> put_status(422) |> json(%{error: format_errors(changeset)})
        end

      {:error, message} ->
        conn |> put_status(422) |> json(%{error: %{agent: [message]}})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, subagent} <- fetch_subagent(conn, id) do
      json(conn, %{data: subagent_json(subagent)})
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, subagent} <- fetch_subagent(conn, id) do
      # A subagent stays in its agent: its runs are already there.
      attrs = Map.drop(params, ["id", "account_id", "agent_id", "agent"])

      case Subagents.update_subagent(subagent, attrs) do
        {:ok, subagent} ->
          json(conn, %{data: subagent_json(subagent)})

        {:error, changeset} ->
          conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    end
  end

  @doc """
  Archive a subagent. The runs stay — this retires the definition, it does not
  erase the history.
  """
  def delete(conn, %{"id" => id} = params) do
    account = conn.assigns.current_account
    force = Map.get(params, "force") in [true, "true"]

    with {:ok, subagent} <- fetch_subagent(conn, id) do
      case Subagents.archive(account.id, subagent.id, force: force) do
        :ok ->
          send_resp(conn, 204, "")

        {:error, :active_run} ->
          conn
          |> put_status(409)
          |> json(%{error: "subagent has an active run — pass force=true to archive anyway"})

        {:error, _} ->
          conn |> put_status(404) |> json(%{error: "not found"})
      end
    end
  end

  @doc "Bring an archived subagent back."
  def restore(conn, %{"subagent_id" => id}) do
    account = conn.assigns.current_account

    with {:ok, subagent} <- fetch_subagent(conn, id) do
      case Subagents.restore(account.id, subagent.id) do
        {:ok, subagent} -> json(conn, %{data: subagent_json(subagent)})
        {:error, :name_taken} -> conn |> put_status(409) |> json(%{error: "a live subagent now has this name"})
        {:error, :agent_archived} -> conn |> put_status(409) |> json(%{error: "its agent is archived — restore the agent first"})
        {:error, _} -> conn |> put_status(404) |> json(%{error: "not found"})
      end
    end
  end

  def status(conn, %{"subagent_id" => subagent_id}) do
    account = conn.assigns.current_account

    with {:ok, subagent} <- fetch_subagent(conn, subagent_id) do
      case Registry.lookup(account.id, subagent.id) do
        {:ok, pid} ->
          # A process can stop idle between the lookup and the call.
          state =
            try do
              Process.get_state(pid)
            catch
              :exit, _ -> %{status: :stopped, subagent_id: subagent.id}
            end

          json(conn, %{data: state})

        :error ->
          json(conn, %{data: %{status: :stopped, subagent_id: subagent.id}})
      end
    end
  end

  def send_message(conn, %{"subagent_id" => subagent_id, "content" => content} = params) do
    account = conn.assigns.current_account
    conversation_key = Map.get(params, "conversation_key")
    context = Map.get(params, "context")
    opts = if is_binary(conversation_key) and conversation_key != "", do: [conversation_key: conversation_key], else: []
    opts = if is_map(context), do: Keyword.put(opts, :context, context), else: opts
    opts = if Map.get(params, "interject") == true, do: Keyword.put(opts, :interject, true), else: opts

    with {:ok, opts} <- put_input_policy_opt(opts, Map.get(params, "input_policy")),
         {:ok, subagent} <- fetch_subagent(conn, subagent_id),
         {:ok, opts} <- put_gard_opt(opts, subagent, Map.get(params, "gard_id")),
         {:ok, opts} <- put_group_opt(opts, subagent, Map.get(params, "group_id")),
         {:ok, origin} <- origin(conn, subagent, params) do
      case Registry.send_message(account.id, subagent.id, content, Keyword.put(opts, :origin, origin)) do
        {:ok, run_id} -> conn |> put_status(202) |> json(%{status: "accepted", run_id: run_id})
        {:error, :busy} -> conn |> put_status(409) |> json(%{error: "subagent is busy"})
        {:error, :indeterminate} -> conn |> put_status(503) |> json(%{error: "indeterminate", message: "the process stopped while taking the message; it may have been accepted. Check the conversation's runs before sending again"})
        {:error, :agent_paused} -> conn |> put_status(409) |> json(%{error: "agent_paused", message: "its Agent is paused"})
        {:error, :group_closed} -> conn |> put_status(409) |> json(%{error: "group_closed", message: "the run group takes no new runs"})
        {:error, reason} -> conn |> put_status(500) |> json(%{error: inspect(reason)})
      end
    else
      {:error, :group_not_found} ->
        conn |> put_status(422) |> json(%{error: %{group_id: ["is not a run group of this subagent's agent"]}})

      {:error, :caller_not_allowed} ->
        conn
        |> put_status(403)
        |> json(%{error: "forbidden", reason: "this key may not name a caller; mint one with acts_for_people"})

      {:error, :bad_caller} ->
        conn |> put_status(422) |> json(%{error: %{caller: [NornsWeb.PersonCaller.error()]}})

      {:error, :origin_run_not_found} ->
        conn |> put_status(422) |> json(%{error: %{origin_run_id: ["is not a run of this subagent's agent"]}})

      {:error, :bad_input_policy} ->
        conn
        |> put_status(422)
        |> json(%{error: %{input_policy: ["must be one of: #{Enum.join(Norns.Subagents.SubagentDef.input_policies(), ", ")}"]}})

      other ->
        other
    end
  end

  def send_message(conn, %{"subagent_id" => _}) do
    conn |> put_status(422) |> json(%{error: "missing required field: content"})
  end

  # A run group must be in the subagent's own Agent (`Norns.Runs.Groups`).
  defp put_group_opt(opts, _subagent, nil), do: {:ok, opts}

  defp put_group_opt(opts, subagent, group_id) do
    with {n, ""} <- Integer.parse(to_string(group_id)),
         %Norns.Runs.Group{agent_id: agent_id} when agent_id == subagent.agent_id <-
           Norns.Runs.Groups.get_group(subagent.account_id, n) do
      {:ok, Keyword.put(opts, :group_id, n)}
    else
      _ -> {:error, :group_not_found}
    end
  end

  # A gard id from another account or agent (or a typo) would create a run no
  # worker can ever serve — reject it as not-found rather than letting it
  # queue to timeout.
  defp subagent_json(subagent) do
    role = subagent |> Graph.for_subagent() |> Graph.roles() |> Map.get(subagent.id)
    NornsWeb.JSON.subagent(subagent, role)
  end

  # Who started the run: the calling key, the caller's own label for where the
  # message came from (`source`, e.g. "signal"), the person it is for when
  # the key acts for people (`caller`), and, when a tool of another run made
  # the call, that run. The run must be in the target's agent: launches
  # can't cross agents, and neither can this.
  defp origin(conn, subagent, params) do
    with {:ok, base} <-
           NornsWeb.PersonCaller.put(
             %{"kind" => "api", "api_key" => conn.assigns[:api_key_name]},
             Map.get(params, "caller"),
             conn.assigns[:acts_for_people] == true
           ) do
      put_origin_run(subagent, params, base)
    end
  end

  defp put_origin_run(subagent, params, base) do

    base =
      case Map.get(params, "source") do
        source when is_binary(source) and source != "" -> Map.put(base, "source", String.slice(source, 0, 64))
        _ -> base
      end

    case Map.get(params, "origin_run_id") do
      nil ->
        {:ok, base}

      run_id ->
        case Runs.fetch_run(subagent.account_id, run_id) do
          {:ok, %{agent_id: agent_id, id: id}} when agent_id == subagent.agent_id ->
            {:ok, Map.merge(base, %{"kind" => "run", "run_id" => id})}

          _ ->
            {:error, :origin_run_not_found}
        end
    end
  end

  # This message only; the subagent's model_config decides otherwise.
  defp put_input_policy_opt(opts, nil), do: {:ok, opts}

  defp put_input_policy_opt(opts, value) do
    case Norns.Subagents.SubagentDef.input_policy(value) do
      nil -> {:error, :bad_input_policy}
      policy -> {:ok, Keyword.put(opts, :input_policy, policy)}
    end
  end

  defp put_gard_opt(opts, _subagent, nil), do: {:ok, opts}

  defp put_gard_opt(opts, subagent, gard_id) do
    case Norns.Gards.get_gard_for_agent(subagent.account_id, gard_id, subagent.agent_id) do
      nil -> {:error, :not_found}
      gard -> {:ok, Keyword.put(opts, :gard_id, gard.id)}
    end
  end

  def runs(conn, %{"subagent_id" => subagent_id}) do
    with {:ok, subagent} <- fetch_subagent(conn, subagent_id) do
      runs = Runs.list_runs(subagent.id)
      json(conn, %{data: Enum.map(runs, &NornsWeb.JSON.run/1)})
    end
  end

  defp fetch_subagent(conn, id) do
    Subagents.fetch_subagent(conn.assigns.current_account.id, id, AgentScope.agents(conn))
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
