defmodule NornsWeb.WorkerChannel do
  use NornsWeb, :channel

  require Logger
  alias Norns.{Gards, Agents, Accounts}
  alias Norns.Gards.Gard
  alias Norns.Accounts.ApiKey
  alias Norns.Workers.{ServerlessWorker, ServerlessWorkers, WorkerRegistry}
  alias Norns.Connections
  alias Norns.Connections.{Connection, Feedback, Gateways, Outbound, Router}

  @impl true
  def join("worker:lobby", params, socket) do
    with :ok <- validate_registration(params),
         {:ok, capabilities} <- parse_capabilities(Map.get(params, "capabilities")),
         account_id <- socket.assigns.account_id,
         :ok <- check_key_scope(socket.assigns[:api_key], capabilities, params),
         {:ok, agents} <- worker_agents(account_id, Map.get(socket.assigns, :agents, :all), params),
         {:ok, gard_id} <- claim_gard(account_id, params),
         {:ok, connectors} <- parse_connectors(Map.get(params, "connectors")),
         :ok <- check_shared(agents, connectors),
         :ok <- WorkerRegistry.register_worker(account_id, params["worker_id"], self(), params["tools"],
           capabilities: capabilities,
           features: parse_features(Map.get(params, "features")),
           gard: gard_id,
           agents: agents
         ) do
      watch_key(socket.assigns[:api_key] || socket.assigns[:watch_key])
      Norns.Tools.WorkerTools.record(account_id, params["worker_id"], params["tools"], gard: gard_id, agents: recorded_agents(account_id, agents))

      socket =
        socket
        |> assign(:worker_id, params["worker_id"])
        |> assign(:gard, gard_id)
        |> assign(:agents, agents)
        |> assign(:connectors, connectors)
        |> start_gateway(account_id, params["worker_id"], agents, connectors)

      {:ok, socket}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def handle_in("tool_result", %{"task_id" => task_id} = payload, socket) do
    WorkerRegistry.deliver_result(task_id, payload)
    {:reply, :ok, socket}
  end

  # The worker is shutting down cleanly: stop sending it new tasks, let it
  # finish and report the ones it has, then it leaves. Without this a
  # supervisor restart (volund, a Fly reconciler) fails every in-flight task
  # and hands new ones to a worker that is about to exit.
  def handle_in("drain", _params, socket) do
    WorkerRegistry.drain_worker(socket.assigns.account_id, socket.assigns.worker_id)
    {:reply, :ok, socket}
  end

  # -- gateway: a worker that serves connectors (Norns.Connections) --

  # One message a connection's listener heard. Only the gateway holding the
  # connection may hand its messages in.
  def handle_in("connection_inbound", %{"connection_id" => id, "message" => %{} = message}, socket) do
    with true <- Gateways.owns?(id),
         %Connection{} = connection <- Connections.get_connection(socket.assigns.account_id, id),
         {:ok, result} <- Router.inbound(connection, message) do
      {:reply, {:ok, result}, socket}
    else
      false -> {:reply, {:error, %{reason: "not_held"}}, socket}
      nil -> {:reply, {:error, %{reason: "not_found"}}, socket}
      {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  # The listener's state: "listening" or "error", with a line of detail and
  # the identity it is listening as ("@mimir in Deeptree").
  def handle_in("connection_status", %{"connection_id" => id, "status" => _} = params, socket) do
    with true <- Gateways.owns?(id),
         %Connection{} = connection <- Connections.get_connection(socket.assigns.account_id, id),
         {:ok, _} <- Connections.set_status(connection, Map.take(params, ["status", "detail", "identity"]) |> rename_detail()) do
      {:reply, :ok, socket}
    else
      _ -> {:reply, {:error, %{reason: "invalid_status"}}, socket}
    end
  end

  # Whether an outbound message went, and the service's id for it
  # (`external_id`), which later feedback on it names.
  def handle_in("connection_sent", %{"connection_id" => id, "message_id" => message_id} = params, socket) do
    if Gateways.owns?(id) do
      Outbound.delivered(id, message_id, Map.get(params, "ok", true) == true, params["detail"], params["external_id"])
      {:reply, :ok, socket}
    else
      {:reply, {:error, %{reason: "not_held"}}, socket}
    end
  end

  # A reaction to, or edit of, one of the agent's messages: recorded as an
  # outcome on the run that sent it (`Norns.Connections.Feedback`).
  def handle_in("connection_feedback", %{"connection_id" => id, "feedback" => %{} = feedback}, socket) do
    with true <- Gateways.owns?(id),
         %Connection{} = connection <- Connections.get_connection(socket.assigns.account_id, id),
         {:ok, event} <- Feedback.record(connection, feedback) do
      {:reply, {:ok, %{run_id: event.run_id, label: event.payload["label"]}}, socket}
    else
      false -> {:reply, {:error, %{reason: "not_held"}}, socket}
      nil -> {:reply, {:error, %{reason: "not_found"}}, socket}
      {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  # Ports arrive on the worker channel rather than a separate HTTP call —
  # reuses the worker's authentication, and the gard is inferred from the
  # connection (the worker declared it at join; re-specifying it per port
  # would be a class of mismatch errors).
  def handle_in("register_port", %{"internal_port" => _} = params, socket) do
    case socket.assigns[:gard] do
      nil ->
        {:reply, {:error, %{reason: "no gard"}}, socket}

      gard_id ->
        case Gards.register_port(gard_id, params) do
          {:ok, port} ->
            {:reply, {:ok, %{id: port.id, internal_port: port.internal_port, url: port.url}}, socket}

          {:error, changeset} ->
            {:reply, {:error, %{reason: format_errors(changeset)}}, socket}
        end
    end
  end

  @impl true
  def handle_info({:push_tool_task, task}, socket) do
    push(socket, "tool_task", task)
    {:noreply, socket}
  end

  def handle_info({:llm_task, task}, socket) do
    Logger.info("Pushing llm_task to worker #{socket.assigns[:worker_id]}, task_id=#{task[:task_id]}")
    push(socket, "llm_task", task)
    {:noreply, socket}
  end

  def handle_info({:connection_deliver, payload}, socket) do
    push(socket, "connection_deliver", payload)
    {:noreply, socket}
  end

  def handle_info(:claim_connections, socket) do
    {:noreply, claim_connections(socket)}
  end

  # A connection was created, changed or removed. If this gateway holds it,
  # it stops it (the listener restarts with the new settings if it may
  # still hold it); then it claims whatever it may.
  def handle_info({:connection_changed, id}, socket) do
    if Gateways.owns?(id) do
      push(socket, "connection_stop", %{connection_id: id})
      Gateways.release(id)
      Gateways.broadcast_released(socket.assigns.account_id)
    end

    {:noreply, claim_connections(socket)}
  end

  def handle_info(:connections_released, socket) do
    {:noreply, claim_connections(socket)}
  end

  def handle_info({:connection_message, _id}, socket), do: {:noreply, socket}
  def handle_info({:connection_status, _id}, socket), do: {:noreply, socket}

  # The gard this worker claimed was destroyed — close the connection. This
  # runs terminate → unregister, which fails our in-flight tasks so waiting
  # subagents get an error instead of a timeout.
  def handle_info(:gard_destroyed, socket) do
    push(socket, "gard_destroyed", %{})
    {:stop, :normal, socket}
  end

  # The key this worker joined on was revoked — same exit as a destroyed
  # gard. A revoked key must not go on serving tasks just because its
  # connection predates the revocation.
  def handle_info({:api_key_revoked, _key_id}, socket) do
    push(socket, "key_revoked", %{})
    {:stop, :normal, socket}
  end

  @impl true
  def terminate(_reason, socket) do
    if worker_id = socket.assigns[:worker_id] do
      release_connections(socket)
      WorkerRegistry.unregister_worker(socket.assigns.account_id, worker_id, self())
      Norns.Tools.WorkerTools.touch(socket.assigns.account_id, worker_id)
    end

    :ok
  end

  defp parse_connectors(connectors) do
    case Gateways.parse_connectors(connectors) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, _} -> {:error, %{reason: "invalid_registration", code: "invalid_connectors"}}
    end
  end

  defp start_gateway(socket, _account_id, _worker_id, _agents, []), do: socket

  defp start_gateway(socket, account_id, worker_id, agents, connectors) do
    Gateways.register(account_id, %{worker_id: worker_id, agents: agents, connectors: connectors})
    Phoenix.PubSub.subscribe(Norns.PubSub, Connections.topic(account_id))
    send(self(), :claim_connections)
    socket
  end

  # Claim each connection this gateway may hold and no one holds yet, and
  # hand it the connection's settings and secrets, then anything it should
  # have sent while no gateway held it.
  defp claim_connections(socket) do
    names = Enum.map(socket.assigns[:connectors] || [], & &1["name"])

    if names != [] do
      account_id = socket.assigns.account_id

      for connection <- Connections.claimable(account_id, socket.assigns.agents, names),
          not Gateways.owns?(connection.id),
          Gateways.claim(connection.id, socket.assigns.worker_id) == :ok do
        case Connections.start_payload(connection) do
          {:ok, payload} ->
            push(socket, "connection_start", payload)
            Enum.each(Outbound.pending(connection.id), &push(socket, "connection_deliver", Outbound.payload(&1)))

          {:error, reason} ->
            Gateways.release(connection.id)
            Connections.set_status(connection, %{"status" => "error", "status_detail" => "secrets unreadable: #{reason}"})
        end
      end
    end

    socket
  end

  defp release_connections(socket) do
    if socket.assigns[:connectors] not in [nil, []] do
      held = Registry.keys(Norns.ConnectionOwners, self())
      Enum.each(held, &Gateways.release/1)

      for id <- held, connection = Norns.Repo.get(Connection, id) do
        Connections.set_status(connection, %{"status" => "waiting", "status_detail" => "gateway left"})
      end

      if held != [], do: Gateways.broadcast_released(socket.assigns.account_id)
    end
  end

  defp rename_detail(params) do
    case Map.pop(params, "detail") do
      {nil, params} -> params
      {detail, params} -> Map.put(params, "status_detail", detail)
    end
  end

  defp validate_registration(%{"worker_id" => worker_id, "tools" => tools})
       when is_binary(worker_id) and worker_id != "" and is_list(tools) do
    case Enum.find(tools, &(not valid_tool_definition?(&1))) do
      nil -> :ok
      _invalid -> {:error, %{reason: "invalid_registration", code: "invalid_tools"}}
    end
  end

  defp validate_registration(_params) do
    {:error, %{reason: "invalid_registration", code: "missing_worker_id_or_tools"}}
  end

  defp valid_tool_definition?(%{"name" => name, "description" => description, "input_schema" => schema} = tool)
       when is_binary(name) and name != "" and is_binary(description) and is_map(schema),
       do: valid_pack?(Map.get(tool, "pack"))

  defp valid_tool_definition?(_tool), do: false

  # A pack is optional; when given it is a short name a tool policy can
  # allow whole (`"packs": ["coding"]`).
  defp valid_pack?(nil), do: true
  defp valid_pack?(pack) when is_binary(pack), do: Regex.match?(~r/\A[a-z0-9][a-z0-9_.-]{0,62}\z/, pack)
  defp valid_pack?(_), do: false

  defp parse_capabilities(nil), do: {:ok, [:tools]}
  defp parse_capabilities(capabilities) when is_list(capabilities) do
    normalized =
      Enum.map(capabilities, fn
        "llm" -> :llm
        "tools" -> :tools
        :llm -> :llm
        :tools -> :tools
        other -> other
      end)

    if Enum.all?(normalized, &(&1 in [:llm, :tools])) do
      {:ok, Enum.uniq(normalized)}
    else
      {:error, %{reason: "invalid_registration", code: "invalid_capabilities"}}
    end
  end

  defp parse_capabilities(_other), do: {:error, %{reason: "invalid_registration", code: "invalid_capabilities"}}

  # Protocol features the worker supports beyond what it serves. Names this
  # core does not know are ignored rather than refused, so a newer SDK still
  # joins an older core and just gets the plain protocol.
  @features %{"message_cache" => :message_cache}

  defp parse_features(features) when is_list(features) do
    features |> Enum.map(&Map.get(@features, &1)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  defp parse_features(_other), do: []

  # A scoped key joins within its scope or not at all: capabilities no wider
  # than the key lists, and only the key's gard — with the claim token still
  # required, since the key says which gard, not that this worker is the one
  # that may hold it. A join on a key revoked since the socket opened is
  # refused too; `watch_key/1` covers the connections that are already in.
  defp check_key_scope(nil, _capabilities, _params), do: :ok

  defp check_key_scope(%ApiKey{} = key, capabilities, params) do
    cond do
      not Accounts.api_key_live?(key) ->
        {:error, %{reason: "key_revoked", code: "key_scope"}}

      not Enum.all?(capabilities, &(&1 in ApiKey.capabilities(key))) ->
        {:error, %{reason: "capabilities_exceed_key_scope", code: "key_scope"}}

      normalize_gard_id(params["gard"]) != {:ok, ApiKey.gard_id(key)} ->
        {:error, %{reason: "gard_not_in_key_scope", code: "key_scope"}}

      true ->
        :ok
    end
  end

  # The agents this connection serves; it is offered to, and takes tasks
  # from, only runs of those agents.
  #
  # A gard's worker serves the gard's agents, and the key it joins on must
  # cover all of them. Any other worker may ask for `agents` ("all", or ids
  # or slugs) within its key's scope. Left out: the agents its serverless
  # declaration names, else the key's agents when it covers only some, else
  # the default agent. So a worker that predates agents serves the default
  # agent, where every subagent that predates them lives, and serving every
  # agent (a shared sandbox provisioner, a host-tools worker) is opt-in.
  defp worker_agents(account_id, key_agents, %{"gard" => gard}) when not is_nil(gard) do
    with {:ok, gard_id} <- normalize_gard_id(gard),
         %Gard{} = gard <- Gards.get_gard(account_id, gard_id) do
      agents = Gard.agents(gard)

      if Agents.subset?(agents, key_agents),
        do: {:ok, agents},
        else: {:error, %{reason: "gard_not_in_key_agents", code: "agent_scope"}}
    else
      _ -> {:error, %{reason: "not_found", code: "gard_claim_failed"}}
    end
  end

  defp worker_agents(_account_id, key_agents, %{"agents" => "shared"}) do
    {:ok, {:shared, key_agents}}
  end

  defp worker_agents(account_id, key_agents, params) do
    case Map.get(params, "agents") do
      # Python SDKs before 0.13 sent their subagent definitions under
      # "agents"; that list is not a scope, and the server never read it.
      [%{} | _] ->
        {:ok, default_agents(account_id, key_agents, params["worker_id"])}

      nil ->
        {:ok, default_agents(account_id, key_agents, params["worker_id"])}

      requested ->
        case Agents.parse_scope(account_id, requested) do
          {:ok, agents} ->
            if Agents.subset?(agents, key_agents),
              do: {:ok, agents},
              else: {:error, %{reason: "agents_exceed_key_scope", code: "agent_scope"}}

          {:error, _message} ->
            {:error, %{reason: "invalid_registration", code: "invalid_agents"}}
        end
    end
  end

  # A shared worker serves Agents that may change under it; it does not
  # also hold connections, which are claimed once, at join.
  defp check_shared({:shared, _}, [_ | _]),
    do: {:error, %{reason: "shared_worker_no_connectors", code: "agent_scope"}}

  defp check_shared(_agents, _connectors), do: :ok

  # The tools page names the Agents a worker served when it joined.
  defp recorded_agents(account_id, {:shared, key_scope}), do: Agents.shared_ids(account_id, key_scope)
  defp recorded_agents(_account_id, agents), do: agents

  defp default_agents(account_id, key_agents, worker_id) do
    declared =
      case ServerlessWorkers.get_by_worker_id(account_id, worker_id) do
        %ServerlessWorker{} = w -> ServerlessWorker.agents(w)
        nil -> nil
      end

    cond do
      declared != nil and Agents.subset?(declared, key_agents) -> declared
      key_agents == :all -> [Agents.default_agent!(account_id).id]
      true -> key_agents
    end
  end

  defp watch_key(nil), do: :ok
  defp watch_key(%ApiKey{} = key), do: Phoenix.PubSub.subscribe(Norns.PubSub, Accounts.api_key_topic(key))

  defp claim_gard(_account_id, %{"gard" => nil}), do: {:ok, nil}

  defp claim_gard(account_id, %{"gard" => gard_id} = params) when not is_nil(gard_id) do
    case normalize_gard_id(gard_id) do
      {:ok, gard_id} ->
        case Gards.claim(account_id, gard_id, params["claim_token"]) do
          :ok -> {:ok, gard_id}
          {:error, reason} -> {:error, %{reason: to_string(reason), code: "gard_claim_failed"}}
        end

      :error ->
        {:error, %{reason: "not_found", code: "gard_claim_failed"}}
    end
  end

  defp claim_gard(_account_id, _params), do: {:ok, nil}

  defp normalize_gard_id(id) when is_integer(id), do: {:ok, id}

  defp normalize_gard_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {parsed, ""} -> {:ok, parsed}
      _ -> :error
    end
  end

  defp normalize_gard_id(_), do: :error

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
