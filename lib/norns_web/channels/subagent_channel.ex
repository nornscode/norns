defmodule NornsWeb.SubagentChannel do
  use NornsWeb, :channel

  alias Norns.Subagents

  @impl true
  def join("agent:" <> subagent_id_str, _params, socket) do
    agents =
      case socket.assigns[:creator] do
        %{key_id: key_id} -> Norns.Agents.created_by(key_id)
        _ -> Map.get(socket.assigns, :agents, :all)
      end

    # The socket may outlive its key; listen first so no revoke is missed.
    key = socket.assigns[:api_key]
    if key, do: Phoenix.PubSub.subscribe(Norns.PubSub, Norns.Accounts.api_key_topic(key))

    # The subagent must be this account's, and in the key's agents.
    with true <- is_nil(key) or Norns.Accounts.api_key_live?(key),
         {:ok, subagent} <- Subagents.fetch_subagent(socket.assigns.account_id, subagent_id_str, agents) do
      {:ok, socket |> assign(:subagent_id, subagent.id) |> assign(:agent_id, subagent.agent_id)}
    else
      false -> {:error, %{reason: "key_revoked"}}
      {:error, :not_found} -> {:error, %{reason: "not found"}}
    end
  end

  @impl true
  def handle_in("send_message", %{"content" => content} = params, socket) do
    account_id = socket.assigns.account_id
    subagent_id = socket.assigns.subagent_id

    origin = %{"kind" => "api", "source" => "socket", "api_key" => socket.assigns[:api_key_name]}

    with {:ok, gard_id} <- validate_gard(account_id, socket.assigns[:agent_id], Map.get(params, "gard_id")),
         {:ok, origin} <-
           NornsWeb.PersonCaller.put(origin, Map.get(params, "caller"), socket.assigns[:acts_for_people] == true),
         {:ok, run_id} <-
           Norns.Subagents.Registry.send_message(account_id, subagent_id, content,
             gard_id: gard_id,
             origin: Map.reject(origin, fn {_k, v} -> is_nil(v) end)
           ) do
      {:reply, {:ok, %{run_id: run_id}}, socket}
    else
      {:error, :gard_not_found} -> {:reply, {:error, %{reason: "gard not found"}}, socket}
      {:error, :caller_not_allowed} -> {:reply, {:error, %{reason: "this key may not name a caller"}}, socket}
      {:error, :bad_caller} -> {:reply, {:error, %{reason: "caller " <> NornsWeb.PersonCaller.error()}}, socket}
      {:error, :busy} -> {:reply, {:error, %{reason: "agent is busy"}}, socket}
      {:error, :agent_paused} -> {:reply, {:error, %{reason: "agent_paused"}}, socket}
      {:error, reason} -> {:reply, {:error, %{reason: inspect(reason)}}, socket}
    end
  end

  # A gard id from another account or agent (or a typo) would create a run no
  # worker can ever serve — reject it up front rather than letting it queue
  # to timeout.
  defp validate_gard(_account_id, _agent_id, nil), do: {:ok, nil}

  defp validate_gard(account_id, agent_id, gard_id) do
    case Norns.Gards.get_gard_for_agent(account_id, gard_id, agent_id) do
      nil -> {:error, :gard_not_found}
      gard -> {:ok, gard.id}
    end
  end

  # Forward PubSub broadcasts from the subagent process to the WebSocket client
  @impl true
  def handle_info({:api_key_revoked, _key_id}, socket) do
    push(socket, "key_revoked", %{})
    {:stop, :normal, socket}
  end

  def handle_info({event, payload}, socket) when is_atom(event) do
    push(socket, Atom.to_string(event), payload)
    {:noreply, socket}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}
end
