defmodule NornsWeb.AgentLive do
  use NornsWeb, :live_view

  import NornsWeb.AgentGraph

  alias Norns.{Agents, Runs}
  alias Norns.Agents.{Graph, Registry}

  @impl true
  def mount(%{"id" => id}, session, socket) do
    case load_tenant(session) do
      {:ok, tenant} ->
        agent = Agents.get_agent!(id)

        if agent.tenant_id != tenant.id do
          {:ok, push_navigate(socket, to: "/")}
        else
          if connected?(socket) do
            Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{agent.id}")
          end

          runs = Runs.list_runs(agent.id)
          state = get_process_state(tenant.id, agent.id)

          config = agent.model_config || %{}

          {:ok,
           assign(socket,
             tenant: tenant,
             current_tenant: tenant,
             agent: agent,
             page_title: agent.name,
             runs: runs,
             state: state,
             events: [],
             message: "",
             editing_config: false,
             prompt_expanded: false,
             config: config
           )
           |> assign_graph()}
        end

      :error ->
        {:ok, push_navigate(assign(socket, current_tenant: nil), to: "/")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mb-6">
      <.link navigate="/" class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">&larr; agents</.link>
    </div>

    <div class="flex items-center gap-3 mb-6">
      <span class={["w-2.5 h-2.5 rounded-full", status_color(@state)]}></span>
      <h1 class="text-xl font-bold text-gray-900 dark:text-white"><%= @agent.name %></h1>
      <span class="text-xs text-gray-500"><%= @agent.model %></span>
      <.role_badge role={@role} />
      <%= if @agent.role do %>
        <span class="text-xs text-gray-400" title="set on the agent, not worked out from the graph">pinned</span>
      <% end %>
    </div>

    <%= if @parents != [] do %>
      <p id="launched-by" class="text-xs text-gray-500 -mt-4 mb-6">
        Launched by
        <%= for {parent, i} <- Enum.with_index(@parents) do %><%= if i > 0, do: ", " %><.link navigate={"/agents/#{parent.id}"} class="text-gray-700 dark:text-gray-300 hover:text-blue-600 dark:hover:text-blue-400"><%= parent.name %></.link><% end %>
        · <.link navigate={"/realms/#{@agent.realm_id}"} class="hover:text-gray-700 dark:hover:text-gray-400">realm graph &rarr;</.link>
      </p>
    <% end %>

    <%!-- Constellation: what this agent launches, all the way down --%>
    <%= if @subgraph.edges != [] do %>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-4">
        <div class="flex items-center justify-between mb-3">
          <span class="text-xs text-gray-500 font-medium">Agent graph</span>
          <.link navigate={"/realms/#{@agent.realm_id}"} class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">whole realm &rarr;</.link>
        </div>
        <.agent_graph graph={@subgraph} focus={@agent.id} id="agent-graph" />
        <p class="text-[11px] text-gray-500 mt-2">Solid: launched (&times; count). Dashed: on the allowlist, never launched.</p>
      </div>
    <% end %>

    <%!-- Agent info --%>
    <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-4">
      <% long_prompt = long_prompt?(@agent.system_prompt) %>
      <% clamped = long_prompt and not @prompt_expanded %>
      <div class="flex items-center justify-between mb-1">
        <span class="text-xs text-gray-500">System Prompt</span>
        <button :if={long_prompt} phx-click="toggle_prompt" class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">
          <%= if @prompt_expanded, do: "collapse", else: "show all" %>
        </button>
      </div>
      <div id="system-prompt" class={clamped && "relative max-h-24 overflow-hidden"}>
        <.markdown text={@agent.system_prompt} class="text-sm text-gray-700 dark:text-gray-300" />
        <div :if={clamped} class="absolute inset-x-0 bottom-0 h-10 bg-linear-to-t from-gray-50 dark:from-gray-900 to-transparent"></div>
      </div>
    </div>

    <div class="flex items-center gap-6 text-sm mb-6 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-4 py-2">
      <div>
        <span class="text-xs text-gray-500">Status:</span>
        <span class="ml-1"><%= if @state, do: @state.status, else: "stopped" %></span>
      </div>
      <div>
        <span class="text-xs text-gray-500">Step:</span>
        <span class="ml-1"><%= if @state, do: @state.step, else: "-" %></span>
      </div>
      <div>
        <span class="text-xs text-gray-500">Max Steps:</span>
        <span class="ml-1"><%= @agent.max_steps %></span>
      </div>
    </div>

    <%!-- Config --%>
    <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-6">
      <div class="flex items-center justify-between mb-3">
        <span class="text-xs text-gray-500 font-medium">Configuration</span>
        <button phx-click="toggle_config_edit" class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">
          <%= if @editing_config, do: "cancel", else: "edit" %>
        </button>
      </div>

      <%= if @editing_config do %>
        <form phx-submit="save_config" class="space-y-3">
          <div class="grid grid-cols-2 gap-3">
            <div>
              <label class="text-xs text-gray-500 block mb-1">Model</label>
              <input type="text" name="model" value={@agent.model}
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500" />
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">Max Steps</label>
              <input type="number" name="max_steps" value={@agent.max_steps}
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500" />
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">On Failure</label>
              <select name="on_failure"
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
                <option value="stop" selected={@config["on_failure"] != "retry_last_step"}>stop</option>
                <option value="retry_last_step" selected={@config["on_failure"] == "retry_last_step"}>retry_last_step</option>
              </select>
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">Checkpoint Policy</label>
              <select name="checkpoint_policy"
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
                <option value="on_tool_call" selected={@config["checkpoint_policy"] not in ["every_step", "manual"]}>on_tool_call</option>
                <option value="every_step" selected={@config["checkpoint_policy"] == "every_step"}>every_step</option>
                <option value="manual" selected={@config["checkpoint_policy"] == "manual"}>manual</option>
              </select>
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">Role</label>
              <select name="role"
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
                <option value="" selected={@agent.role == nil}>auto (<%= role_label(@derived_role) %>)</option>
                <option value="entry_point" selected={@agent.role == "entry_point"}>entry point</option>
                <option value="subagent" selected={@agent.role == "subagent"}>sub-agent</option>
              </select>
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">Context Window</label>
              <input type="number" name="context_window" value={@config["context_window"] || 20}
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500" />
            </div>
          </div>
          <button type="submit" class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-1.5 rounded hover:bg-gray-800 dark:hover:bg-gray-200">
            Save
          </button>
        </form>
      <% else %>
        <div class="grid grid-cols-3 gap-x-6 gap-y-1 text-sm">
          <div>
            <span class="text-gray-500">Model:</span>
            <span class="text-gray-700 dark:text-gray-300 ml-1"><%= @agent.model %></span>
          </div>
          <div>
            <span class="text-gray-500">On Failure:</span>
            <span class="text-gray-700 dark:text-gray-300 ml-1"><%= @config["on_failure"] || "stop" %></span>
          </div>
          <div>
            <span class="text-gray-500">Checkpoint:</span>
            <span class="text-gray-700 dark:text-gray-300 ml-1"><%= @config["checkpoint_policy"] || "on_tool_call" %></span>
          </div>
          <div>
            <span class="text-gray-500">Context Window:</span>
            <span class="text-gray-700 dark:text-gray-300 ml-1"><%= @config["context_window"] || 20 %></span>
          </div>
          <div>
            <span class="text-gray-500">Max Steps:</span>
            <span class="text-gray-700 dark:text-gray-300 ml-1"><%= @agent.max_steps %></span>
          </div>
        </div>
      <% end %>
    </div>

    <%!-- Controls --%>
    <div class="flex items-center gap-3 mb-6">
      <form phx-submit="send_message" class="flex items-center gap-2 flex-1">
        <input type="text" name="content" value={@message} placeholder="Send a message..."
          class="flex-1 bg-gray-50 dark:bg-gray-900 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500" />
        <button type="submit" class="text-xs text-blue-600 dark:text-blue-400 hover:text-blue-700 dark:hover:text-blue-300 border border-blue-300 dark:border-blue-900 px-3 py-1.5 rounded">
          send
        </button>
      </form>
    </div>

    <%!-- Live events --%>
    <%= if @events != [] do %>
      <div class="mb-6">
        <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Live Events</h2>
        <div class="space-y-1 max-h-60 overflow-y-auto">
          <%= for event <- Enum.reverse(@events) do %>
            <div class="text-xs text-gray-600 dark:text-gray-400 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-1.5">
              <span class={event_color(event.type)}><%= event.type %></span>
              <span class="text-gray-500 dark:text-gray-600 ml-2"><%= event.detail %></span>
            </div>
          <% end %>
        </div>
      </div>
    <% end %>

    <%!-- Runs --%>
    <div class="flex items-center justify-between mb-2">
      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400">Runs</h2>
      <.link navigate={"/runs?agent_id=#{@agent.id}"} class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">filter in runs &rarr;</.link>
    </div>
    <%= if @runs == [] do %>
      <p class="text-gray-500 dark:text-gray-600 text-xs">No runs yet.</p>
    <% else %>
      <div class="space-y-4">
        <%= for {conv_id, runs} <- group_runs_by_conversation(@runs) do %>
          <%= if conv_id do %>
            <div class="text-xs text-gray-500 dark:text-gray-600 mt-1">conversation #<%= conv_id %></div>
          <% end %>
          <div class="space-y-1">
            <%= for run <- runs do %>
              <.link navigate={"/agents/#{run.agent_id}/runs/#{run.id}"} class="flex items-center justify-between bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-4 py-2 hover:border-gray-300 dark:hover:border-gray-700">
                <div class="flex items-center gap-3 min-w-0">
                  <span class={["w-1.5 h-1.5 rounded-full shrink-0", run_status_color(run.status)]}></span>
                  <span class="text-xs text-gray-600 dark:text-gray-400 shrink-0">Run #<%= run.id %></span>
                  <span class="text-xs text-gray-500 dark:text-gray-600 shrink-0"><%= run.status %></span>
                  <%= if preview = run_input_preview(run) do %>
                    <span class="text-xs text-gray-500 truncate"><%= preview %></span>
                  <% end %>
                </div>
                <.local_time id={"run-#{run.id}-at"} at={run.inserted_at} class="text-xs text-gray-500 dark:text-gray-600 shrink-0 ml-3" />
              </.link>
            <% end %>
          </div>
        <% end %>
      </div>
    <% end %>
    """
  end

  @impl true
  def handle_event("toggle_config_edit", _params, socket) do
    {:noreply, assign(socket, editing_config: !socket.assigns.editing_config)}
  end

  def handle_event("toggle_prompt", _params, socket) do
    {:noreply, assign(socket, prompt_expanded: !socket.assigns.prompt_expanded)}
  end

  def handle_event("save_config", params, socket) do
    agent = socket.assigns.agent

    config =
      (agent.model_config || %{})
      |> Map.merge(%{
        "on_failure" => params["on_failure"],
        "checkpoint_policy" => params["checkpoint_policy"],
        "context_window" => params["context_window"]
      })

    max_steps =
      case Integer.parse(params["max_steps"] || "") do
        {n, ""} when n > 0 -> n
        _ -> agent.max_steps
      end

    case Agents.update_agent(agent, %{
           model: String.trim(params["model"] || agent.model),
           max_steps: max_steps,
           model_config: config,
           role: Map.get(params, "role", agent.role)
         }) do
      {:ok, updated_agent} ->
        {:noreply,
         assign(socket,
           agent: updated_agent,
           config: updated_agent.model_config || %{},
           editing_config: false
         )
         |> assign_graph()
         |> put_flash(:info, "Configuration saved")}

      {:error, _changeset} ->
        {:noreply, socket |> put_flash(:error, "Failed to save configuration")}
    end
  end

  def handle_event("send_message", %{"content" => content}, socket) when content != "" do
    agent = socket.assigns.agent
    tenant = socket.assigns.tenant

    case Registry.send_message(tenant.id, agent.id, content, origin: %{"kind" => "dashboard"}) do
      {:ok, run_id} ->
        events = [%{type: "message_sent", detail: "run ##{run_id}: #{String.slice(content, 0, 60)}"} | socket.assigns.events]
        {:noreply, assign(socket, message: "", events: events, state: %{status: :running, step: 0})}

      {:error, :busy} ->
        {:noreply, socket |> put_flash(:error, "Agent is busy")}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, "Error: #{inspect(reason)}")}
    end
  end

  def handle_event("send_message", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:agent_started, %{run_id: run_id}}, socket) do
    events = [%{type: "agent_started", detail: "run ##{run_id}"} | socket.assigns.events]
    runs = Runs.list_runs(socket.assigns.agent.id)
    state = get_process_state(socket.assigns.tenant.id, socket.assigns.agent.id)
    {:noreply, assign(socket, events: events, runs: runs, state: state)}
  end

  def handle_info({:llm_response, %{stop_reason: sr, step: step}}, socket) do
    events = [%{type: "llm_response", detail: "step #{step}, #{sr}"} | socket.assigns.events]
    state = get_process_state(socket.assigns.tenant.id, socket.assigns.agent.id)
    {:noreply, assign(socket, events: events, state: state)}
  end

  def handle_info({:tool_call, %{name: name}}, socket) do
    events = [%{type: "tool_call", detail: name} | socket.assigns.events]
    {:noreply, assign(socket, events: events)}
  end

  def handle_info({:tool_result, %{tool_use_id: id, content: content}}, socket) do
    preview = content |> Norns.Runtime.Content.to_text() |> String.slice(0, 60)
    events = [%{type: "tool_result", detail: "#{id}: #{preview}"} | socket.assigns.events]
    {:noreply, assign(socket, events: events)}
  end

  def handle_info({:completed, %{output: output}}, socket) do
    preview = String.slice(output || "", 0, 80)
    events = [%{type: "completed", detail: preview} | socket.assigns.events]
    runs = Runs.list_runs(socket.assigns.agent.id)
    state = get_process_state(socket.assigns.tenant.id, socket.assigns.agent.id)
    {:noreply, assign(socket, events: events, runs: runs, state: state)}
  end


  def handle_info({:error, %{error: reason}}, socket) do
    events = [%{type: "error", detail: String.slice(reason, 0, 100)} | socket.assigns.events]
    state = get_process_state(socket.assigns.tenant.id, socket.assigns.agent.id)
    {:noreply, assign(socket, events: events, state: state)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp assign_graph(socket) do
    agent = socket.assigns.agent
    graph = Graph.for_agent(agent)
    node = Graph.get_node(graph, agent.id)

    assign(socket,
      role: (node && node.role) || "entry_point",
      derived_role: Graph.derived_role(graph, agent.id),
      parents: Graph.parents(graph, agent.id),
      subgraph: Graph.reachable(graph, agent.id)
    )
  end

  defp get_process_state(tenant_id, agent_id) do
    case Registry.lookup(tenant_id, agent_id) do
      {:ok, pid} ->
        try do
          Agents.Process.get_state(pid)
        catch
          :exit, _ -> %{status: :running, step: "?"}
        end

      :error ->
        %{status: :stopped, step: 0}
    end
  end

  # Past this the prompt pushes the runs and message box off the first screen,
  # so it starts clamped behind a "show all" toggle.
  @prompt_max_lines 6
  @prompt_max_chars 500

  defp long_prompt?(prompt) when is_binary(prompt) do
    String.length(prompt) > @prompt_max_chars or
      length(String.split(prompt, "\n")) > @prompt_max_lines
  end

  defp long_prompt?(_), do: false

  defp status_color(%{status: :running}), do: "bg-green-400 animate-pulse-dot"
  defp status_color(%{status: :waiting_timer}), do: "bg-yellow-400 animate-pulse-dot"
  defp status_color(%{status: :waiting}), do: "bg-amber-500 animate-pulse-dot"
  defp status_color(%{status: :idle}), do: "bg-blue-400"
  defp status_color(_), do: "bg-gray-400 dark:bg-gray-600"

  defp run_status_color("completed"), do: "bg-green-400"
  defp run_status_color("running"), do: "bg-blue-400 animate-pulse-dot"
  defp run_status_color("failed"), do: "bg-red-400"
  defp run_status_color(_), do: "bg-gray-400 dark:bg-gray-600"

  defp event_color(%{type: "message_sent"}), do: "text-gray-900 dark:text-white"
  defp event_color(%{type: "waiting_timer"}), do: "text-yellow-600 dark:text-yellow-400"
  defp event_color(%{type: "tool_call"}), do: "text-yellow-600 dark:text-yellow-400"
  defp event_color(%{type: "tool_result"}), do: "text-yellow-600 dark:text-yellow-300"
  defp event_color(%{type: "llm_response"}), do: "text-blue-600 dark:text-blue-400"
  defp event_color(%{type: "completed"}), do: "text-green-600 dark:text-green-400"
  defp event_color(%{type: "error"}), do: "text-red-600 dark:text-red-400"
  defp event_color(_), do: "text-gray-600 dark:text-gray-400"

  defp run_input_preview(%{input: %{"user_message" => msg}}) when is_binary(msg) and msg != "" do
    String.slice(msg, 0, 80)
  end

  defp run_input_preview(_), do: nil

  defp group_runs_by_conversation(runs) do
    runs
    |> Enum.group_by(& &1.conversation_id)
    |> Enum.sort_by(fn {_conv_id, runs} -> hd(runs).inserted_at end, {:desc, DateTime})
  end

  defp load_tenant(%{"tenant_id" => tenant_id}) do
    {:ok, Norns.Tenants.get_tenant!(tenant_id)}
  rescue
    _ -> :error
  end

  defp load_tenant(_), do: :error
end
