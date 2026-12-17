defmodule NornsWeb.SubagentLive do
  use NornsWeb, :live_view

  import NornsWeb.SubagentGraph

  alias Norns.{Subagents, Runs}
  alias Norns.Subagents.{Graph, Registry}

  @impl true
  def mount(%{"id" => id}, session, socket) do
    case load_account(session) do
      {:ok, account} ->
        subagent = Subagents.get_subagent!(id)

        if subagent.account_id != account.id do
          {:ok, push_navigate(socket, to: "/")}
        else
          if connected?(socket) do
            Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
          end

          runs = Runs.list_runs(subagent.id)
          state = get_process_state(account.id, subagent.id)

          config = subagent.model_config || %{}

          {:ok,
           assign(socket,
             account: account,
             current_account: account,
             subagent: subagent,
             agent_slug: agent_slug(account.id, subagent.agent_id),
             page_title: subagent.name,
             runs: runs,
             schedules: load_schedules(account.id, subagent.id),
             state: state,
             events: [],
             message: "",
             editing_config: false,
             prompt_expanded: false,
             config: config,
             archive_error: nil
           )
           |> assign_graph()}
        end

      :error ->
        {:ok, push_navigate(assign(socket, current_account: nil), to: "/")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mb-6">
      <.link navigate={"/agents/#{@agent_slug}"} class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">&larr; <%= @agent_slug %></.link>
    </div>

    <div class="flex flex-wrap items-center gap-x-3 gap-y-2 mb-6">
      <span class={["w-2.5 h-2.5 rounded-full", status_color(@state)]}></span>
      <h1 class="text-xl font-bold text-gray-900 dark:text-white [overflow-wrap:anywhere]"><%= @subagent.name %></h1>
      <span class="text-xs text-gray-500"><%= @subagent.model %></span>
      <.role_badge role={@role} />
      <%= if @subagent.role do %>
        <span class="text-xs text-gray-400" title="set on the subagent, not worked out from the graph">pinned</span>
      <% end %>
      <%= if @subagent.archived_at do %>
        <span id="archived-badge" class="text-xs bg-gray-200 dark:bg-gray-800 text-gray-600 dark:text-gray-400 px-2 py-0.5 rounded">archived</span>
        <button id="restore-subagent" phx-click="restore" class="ml-auto text-xs text-blue-600 hover:text-blue-700">Restore</button>
      <% else %>
        <button id="archive-subagent" phx-click="archive"
          data-confirm={"Archive #{@subagent.name}? It leaves the lists and stops taking runs. Its runs stay."}
          class="ml-auto text-xs text-red-600 hover:text-red-700">Archive</button>
      <% end %>
    </div>

    <%= if @archive_error do %>
      <div class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mb-4 text-xs">
        <%= @archive_error %>
        <%= if !@subagent.archived_at do %>
          <button phx-click="archive" phx-value-force="true" class="ml-2 underline">Archive anyway</button>
        <% end %>
      </div>
    <% end %>

    <%= if @parents != [] do %>
      <p id="launched-by" class="text-xs text-gray-500 -mt-4 mb-6">
        Launched by
        <%= for {parent, i} <- Enum.with_index(@parents) do %><%= if i > 0, do: ", " %><.link navigate={"/subagents/#{parent.id}"} class="text-gray-700 dark:text-gray-300 hover:text-blue-600 dark:hover:text-blue-400"><%= parent.name %></.link><% end %>
        · <.link navigate={"/agents/#{@agent_slug}"} class="hover:text-gray-700 dark:hover:text-gray-400">agent graph &rarr;</.link>
      </p>
    <% end %>

    <%!-- Constellation: what this subagent launches, all the way down --%>
    <%= if @subgraph.edges != [] do %>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-4">
        <div class="flex items-center justify-between mb-3">
          <span class="text-xs text-gray-500 font-medium">Subagent graph</span>
          <.link navigate={"/agents/#{@agent_slug}"} class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">whole agent &rarr;</.link>
        </div>
        <.subagent_graph graph={@subgraph} focus={@subagent.id} id="agent-graph" />
        <p class="text-[11px] text-gray-500 mt-2">Solid: launched (&times; count). Dashed: on the allowlist, never launched.</p>
      </div>
    <% end %>

    <%!-- Subagent info --%>
    <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-4">
      <% long_prompt = long_prompt?(@subagent.system_prompt) %>
      <% clamped = long_prompt and not @prompt_expanded %>
      <div class="flex items-center justify-between mb-1">
        <span class="text-xs text-gray-500">System Prompt</span>
        <button :if={long_prompt} phx-click="toggle_prompt" class="text-xs underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">
          <%= if @prompt_expanded, do: "collapse", else: "show all" %>
        </button>
      </div>
      <div id="system-prompt" class={clamped && "relative max-h-24 overflow-hidden"}>
        <.markdown text={@subagent.system_prompt} class="text-sm text-gray-700 dark:text-gray-300" />
        <div :if={clamped} class="absolute inset-x-0 bottom-0 h-10 bg-linear-to-t from-gray-50 dark:from-gray-900 to-transparent"></div>
      </div>
    </div>

    <div class="flex flex-wrap items-center gap-x-6 gap-y-1 text-sm mb-6 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-4 py-2">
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
        <span class="ml-1"><%= @subagent.max_steps %></span>
      </div>
    </div>

    <%!-- Config --%>
    <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-6">
      <div class="flex items-center justify-between mb-3">
        <span class="text-xs text-gray-500 font-medium">Configuration</span>
        <button phx-click="toggle_config_edit" class="text-xs underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">
          <%= if @editing_config, do: "cancel", else: "edit" %>
        </button>
      </div>

      <%= if @editing_config do %>
        <form phx-submit="save_config" class="space-y-3">
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <div>
              <label class="text-xs text-gray-500 block mb-1">Model</label>
              <input type="text" name="model" value={@subagent.model}
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500" />
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">Max Steps</label>
              <input type="number" name="max_steps" value={@subagent.max_steps}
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
                <option value="" selected={@subagent.role == nil}>auto (<%= role_label(@derived_role) %>)</option>
                <option value="entry_point" selected={@subagent.role == "entry_point"}>entry point</option>
                <option value="subagent" selected={@subagent.role == "subagent"}>sub-agent</option>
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
        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-x-6 gap-y-1 text-sm">
          <div>
            <span class="text-gray-500">Model:</span>
            <span class="text-gray-700 dark:text-gray-300 ml-1"><%= @subagent.model %></span>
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
            <span class="text-gray-700 dark:text-gray-300 ml-1"><%= @subagent.max_steps %></span>
          </div>
        </div>
      <% end %>
    </div>

    <%!-- Controls --%>
    <div class="flex items-center gap-3 mb-6">
      <form phx-submit="send_message" class="flex items-center gap-2 flex-1">
        <input type="text" name="content" value={@message} placeholder="Send a message..."
          class="min-w-0 flex-1 bg-gray-50 dark:bg-gray-900 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500" />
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

    <%!-- Schedules: triggers people set up, and follow-ups the subagent set itself --%>
    <%= if @schedules != [] do %>
      <div id="schedules" class="mb-6">
        <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Schedules</h2>
        <div class="space-y-1">
          <%= for {t, next} <- @schedules do %>
            <div id={"schedule-#{t.id}"} class={["text-sm bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2", !t.enabled && "opacity-60"]}>
              <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
                <span class="font-medium text-gray-800 dark:text-gray-200 [overflow-wrap:anywhere]"><%= t.name %></span>
                <%= if t.self_scheduled do %>
                  <span class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5">set by agent</span>
                <% else %>
                  <span class="text-xs text-gray-500 border border-gray-200 dark:border-gray-800 rounded px-1.5">trigger</span>
                <% end %>
                <span class="text-xs text-gray-500 font-mono"><%= schedule_when(t) %></span>
                <span class="ml-auto flex items-center gap-3 text-xs text-gray-500">
                  <%= cond do %>
                    <% next -> %>
                      <span>next <.local_time id={"schedule-next-#{t.id}"} at={next} /></span>
                    <% t.kind == "once" and t.last_fired_at -> %>
                      <span>fired <.local_time id={"schedule-fired-#{t.id}"} at={t.last_fired_at} /></span>
                    <% !t.enabled -> %>
                      <span>off</span>
                    <% true -> %>
                  <% end %>
                  <%= if t.self_scheduled and t.enabled do %>
                    <button phx-click="cancel_schedule" phx-value-id={t.id}
                      data-confirm={"Cancel #{t.name}? The agent will not be woken for it."}
                      class="text-red-600 hover:text-red-700">cancel</button>
                  <% end %>
                </span>
              </div>
              <div class="text-xs text-gray-600 dark:text-gray-400 mt-1 [overflow-wrap:anywhere]"><%= String.slice(t.message, 0, 200) %></div>
              <%= if t.self_scheduled do %>
                <div class="text-[11px] text-gray-500 mt-1">
                  <%= if t.created_by_run_id do %>
                    set in <.link navigate={"/subagents/#{t.subagent_id}/runs/#{t.created_by_run_id}"} class="text-blue-600 dark:text-blue-400 hover:underline">run #<%= t.created_by_run_id %></.link>
                  <% end %>
                  <%= if t.conversation_key do %> · conversation <span class="font-mono"><%= t.conversation_key %></span><% end %>
                  <%= if t.reply_to && t.reply_to["connection"] do %> · replies via <%= t.reply_to["connection"] %><% end %>
                </div>
              <% end %>
            </div>
          <% end %>
        </div>
      </div>
    <% end %>

    <%!-- Runs --%>
    <div class="flex items-center justify-between mb-2">
      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400">Runs</h2>
      <.link navigate={"/runs?subagent_id=#{@subagent.id}"} class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">filter in runs &rarr;</.link>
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
              <.link navigate={"/subagents/#{run.subagent_id}/runs/#{run.id}"} class="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-0.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2 hover:border-gray-300 dark:hover:border-gray-700">
                <div class="flex items-center gap-3 min-w-0">
                  <span class={["w-1.5 h-1.5 rounded-full shrink-0", run_status_color(run.status)]}></span>
                  <span class="text-xs text-gray-600 dark:text-gray-400 shrink-0">Run #<%= run.id %></span>
                  <span class="text-xs text-gray-500 dark:text-gray-600 shrink-0"><%= run.status %></span>
                  <%= if preview = run_input_preview(run) do %>
                    <span class="text-xs text-gray-500 truncate"><%= preview %></span>
                  <% end %>
                </div>
                <.local_time id={"run-#{run.id}-at"} at={run.inserted_at} class="text-xs text-gray-500 dark:text-gray-600 shrink-0 pl-[18px] sm:pl-0 sm:ml-3" />
              </.link>
            <% end %>
          </div>
        <% end %>
      </div>
    <% end %>
    """
  end

  @impl true
  def handle_event("archive", params, socket) do
    %{account: account, subagent: subagent} = socket.assigns

    case Subagents.archive(account.id, subagent.id, force: params["force"] == "true") do
      :ok ->
        {:noreply, assign(socket, subagent: Subagents.get_subagent!(subagent.id), archive_error: nil)}

      {:error, :active_run} ->
        {:noreply, assign(socket, archive_error: "#{subagent.name} has a run under way.")}

      {:error, :not_found} ->
        {:noreply, assign(socket, subagent: Subagents.get_subagent!(subagent.id))}
    end
  end

  def handle_event("restore", _params, socket) do
    %{account: account, subagent: subagent} = socket.assigns

    case Subagents.restore(account.id, subagent.id) do
      {:ok, subagent} -> {:noreply, assign(socket, subagent: subagent, archive_error: nil)}
      {:error, :name_taken} -> {:noreply, assign(socket, archive_error: "A live subagent now has the name #{subagent.name}.")}
      {:error, :agent_archived} -> {:noreply, assign(socket, archive_error: "Its agent #{socket.assigns.agent_slug} is archived. Restore the agent first.")}
      {:error, _} -> {:noreply, socket}
    end
  end

  def handle_event("toggle_config_edit", _params, socket) do
    {:noreply, assign(socket, editing_config: !socket.assigns.editing_config)}
  end

  def handle_event("toggle_prompt", _params, socket) do
    {:noreply, assign(socket, prompt_expanded: !socket.assigns.prompt_expanded)}
  end

  def handle_event("save_config", params, socket) do
    subagent = socket.assigns.subagent

    config =
      (subagent.model_config || %{})
      |> Map.merge(%{
        "on_failure" => params["on_failure"],
        "checkpoint_policy" => params["checkpoint_policy"],
        "context_window" => params["context_window"]
      })

    max_steps =
      case Integer.parse(params["max_steps"] || "") do
        {n, ""} when n > 0 -> n
        _ -> subagent.max_steps
      end

    case Subagents.update_subagent(subagent, %{
           model: String.trim(params["model"] || subagent.model),
           max_steps: max_steps,
           model_config: config,
           role: Map.get(params, "role", subagent.role)
         }) do
      {:ok, updated_subagent} ->
        {:noreply,
         assign(socket,
           subagent: updated_subagent,
           config: updated_subagent.model_config || %{},
           editing_config: false
         )
         |> assign_graph()
         |> put_flash(:info, "Configuration saved")}

      {:error, _changeset} ->
        {:noreply, socket |> put_flash(:error, "Failed to save configuration")}
    end
  end

  def handle_event("send_message", %{"content" => content}, socket) when content != "" do
    subagent = socket.assigns.subagent
    account = socket.assigns.account

    case Registry.send_message(account.id, subagent.id, content, origin: %{"kind" => "dashboard"}) do
      {:ok, run_id} ->
        events = [%{type: "message_sent", detail: "run ##{run_id}: #{String.slice(content, 0, 60)}"} | socket.assigns.events]
        {:noreply, assign(socket, message: "", events: events, state: %{status: :running, step: 0})}

      {:error, :busy} ->
        {:noreply, socket |> put_flash(:error, "Subagent is busy")}

      {:error, :agent_paused} ->
        {:noreply, socket |> put_flash(:error, "Its Agent is paused. Resume it on the Agent page.")}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, "Error: #{inspect(reason)}")}
    end
  end

  def handle_event("send_message", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_schedule", %{"id" => id}, socket) do
    %{account: account, subagent: subagent} = socket.assigns
    _ = Norns.Schedules.cancel(account.id, subagent.id, id)
    {:noreply, assign(socket, schedules: load_schedules(account.id, subagent.id))}
  end

  @impl true
  def handle_info({:agent_started, %{run_id: run_id}}, socket) do
    events = [%{type: "agent_started", detail: "run ##{run_id}"} | socket.assigns.events]
    runs = Runs.list_runs(socket.assigns.subagent.id)
    state = get_process_state(socket.assigns.account.id, socket.assigns.subagent.id)
    {:noreply, assign(socket, events: events, runs: runs, state: state)}
  end

  def handle_info({:llm_response, %{stop_reason: sr, step: step}}, socket) do
    events = [%{type: "llm_response", detail: "step #{step}, #{sr}"} | socket.assigns.events]
    state = get_process_state(socket.assigns.account.id, socket.assigns.subagent.id)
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
    runs = Runs.list_runs(socket.assigns.subagent.id)
    state = get_process_state(socket.assigns.account.id, socket.assigns.subagent.id)
    schedules = load_schedules(socket.assigns.account.id, socket.assigns.subagent.id)
    {:noreply, assign(socket, events: events, runs: runs, state: state, schedules: schedules)}
  end


  def handle_info({:error, %{error: reason}}, socket) do
    events = [%{type: "error", detail: String.slice(reason, 0, 100)} | socket.assigns.events]
    state = get_process_state(socket.assigns.account.id, socket.assigns.subagent.id)
    {:noreply, assign(socket, events: events, state: state)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Every trigger of the subagent with when it next fires: what is live first,
  # then what is spent (fired one-time follow-ups, switched-off triggers).
  defp load_schedules(account_id, subagent_id) do
    account_id
    |> Norns.Triggers.list_triggers(subagent_id)
    |> Enum.map(&{&1, Norns.Schedules.next_fire(&1)})
    |> Enum.sort_by(fn {t, next} -> {!t.enabled, next == nil, next && DateTime.to_unix(next), -t.id} end)
  end

  defp schedule_when(%{kind: "once", fire_at: at}) when not is_nil(at), do: "once"
  defp schedule_when(%{kind: "event", event: event}), do: "on #{event}"
  defp schedule_when(%{cron: cron, timezone: "Etc/UTC"}), do: cron
  defp schedule_when(%{cron: cron, timezone: tz}), do: "#{cron} #{tz}"

  defp assign_graph(socket) do
    subagent = socket.assigns.subagent
    graph = Graph.for_subagent(subagent)
    node = Graph.get_node(graph, subagent.id)

    assign(socket,
      role: (node && node.role) || "entry_point",
      derived_role: Graph.derived_role(graph, subagent.id),
      parents: Graph.parents(graph, subagent.id),
      subgraph: Graph.reachable(graph, subagent.id)
    )
  end

  defp get_process_state(account_id, subagent_id) do
    case Registry.lookup(account_id, subagent_id) do
      {:ok, pid} ->
        try do
          Subagents.Process.get_state(pid)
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

  defp agent_slug(account_id, agent_id) do
    case Norns.Agents.get_agent(account_id, agent_id) do
      %{slug: slug} -> slug
      nil -> "default"
    end
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
