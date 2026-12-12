defmodule NornsWeb.WorkerChannel do
  use NornsWeb, :channel

  require Logger
  alias Norns.{Gards, Agents, Accounts}
  alias Norns.Gards.Gard
  alias Norns.Accounts.ApiKey
  alias Norns.Workers.{ServerlessWorker, ServerlessWorkers, WorkerRegistry}

  @impl true
  def join("worker:lobby", params, socket) do
    with :ok <- validate_registration(params),
         {:ok, capabilities} <- parse_capabilities(Map.get(params, "capabilities")),
         account_id <- socket.assigns.account_id,
         :ok <- check_key_scope(socket.assigns[:api_key], capabilities, params),
         {:ok, agents} <- worker_agents(account_id, Map.get(socket.assigns, :agents, :all), params),
         {:ok, gard_id} <- claim_gard(account_id, params),
         :ok <- WorkerRegistry.register_worker(account_id, params["worker_id"], self(), params["tools"],
           capabilities: capabilities,
           features: parse_features(Map.get(params, "features")),
           gard: gard_id,
           agents: agents
         ) do
      watch_key(socket.assigns[:api_key] || socket.assigns[:watch_key])
      Norns.Tools.WorkerTools.record(account_id, params["worker_id"], params["tools"], gard: gard_id, agents: agents)

      socket =
        socket
        |> assign(:worker_id, params["worker_id"])
        |> assign(:gard, gard_id)
        |> assign(:agents, agents)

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
      WorkerRegistry.unregister_worker(socket.assigns.account_id, worker_id, self())
      Norns.Tools.WorkerTools.touch(socket.assigns.account_id, worker_id)
    end

    :ok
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
