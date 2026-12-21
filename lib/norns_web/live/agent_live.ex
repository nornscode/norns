defmodule NornsWeb.AgentLive do
  @moduledoc """
  One agent: its subagent graph, entry points on the left and the subagents
  they launch to the right. See `Norns.Subagents.Graph` for where the edges
  come from.

  Below the graph, the tools its subagents may call, by pack
  (`Norns.Tools.Catalog.allowed/2`), with any that no live worker serves
  flagged. Where tools come from is the tools page's business.

  The page is live: it listens on the agent's run topic
  (`Norns.Runs.agent_topic/1`), and subagents with a run going light up, as
  do the edges a running subagent was launched along.
  """

  use NornsWeb, :live_view

  import NornsWeb.SubagentGraph

  alias Norns.Subagents.Graph
  alias Norns.Agents
  alias Norns.Agents.{Definition, Grants}
  alias Norns.Runs
  alias Norns.Runs.{Run, Story}

  import Ecto.Query, only: [from: 2]

  # Runs report every step; redraw at most this often.
  @refresh_ms 250

  @impl true
  def mount(%{"agent" => ref}, session, socket) do
    with {:ok, account} <- load_account(session),
         %{} = agent <- Agents.resolve(account.id, ref) do
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Norns.PubSub, Runs.agent_topic(agent.id))
        Phoenix.PubSub.subscribe(Norns.PubSub, "goals:#{agent.id}")
      end

      {:ok,
       socket
       |> assign(account: account, current_account: account, agent: agent, page_title: agent.name, refresh_queued: false, notice: nil, renaming: false, rename_error: nil, editing_caps: false, caps_error: nil, grant_error: nil, editing_workers: false, adding_key: false, key_error: nil)
       |> assign(tools: Norns.Tools.Catalog.allowed(account.id, agent.id))
       |> load()}
    else
      _ -> {:ok, push_navigate(assign(socket, current_account: nil), to: "/")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.crumbs>
      <:crumb navigate="/">agents</:crumb>
      <:crumb><%= @agent.slug %></:crumb>
    </.crumbs>

    <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1 mb-1">
      <h1 class="page-title"><%= @agent.name %></h1>
      <code class="text-xs text-gray-500"><%= @agent.slug %></code>
      <button id="rename-agent" phx-click="toggle_rename" class="text-xs underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">rename</button>
      <%= if @paused do %>
        <span id="paused-badge" class="text-xs bg-yellow-100 dark:bg-yellow-900/40 text-yellow-800 dark:text-yellow-300 px-2 py-0.5 rounded">paused</span>
      <% end %>
      <%= if is_nil(@agent.archived_at) do %>
        <%= if @paused do %>
          <button id="resume-agent" phx-click="resume" class="ml-auto text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-1 rounded">Resume</button>
        <% else %>
          <button id="pause-agent" phx-click="pause"
            data-confirm={"Pause #{@agent.name}? Runs under way are cancelled. Until you resume it, triggers don't fire, new runs are refused, and hook and connection messages wait."}
            class="ml-auto text-xs border border-gray-300 dark:border-gray-700 text-gray-700 dark:text-gray-300 hover:border-gray-500 px-3 py-1 rounded">Pause</button>
        <% end %>
      <% end %>
      <%= if @agent.archived_at do %>
        <span id="archived-badge" class="text-xs bg-gray-200 dark:bg-gray-800 text-gray-600 dark:text-gray-400 px-2 py-0.5 rounded">archived</span>
        <button id="restore-agent" phx-click="restore" class="ml-auto text-xs text-blue-600 hover:text-blue-700">Restore</button>
      <% end %>
    </div>
    <%= if @renaming do %>
      <form id="rename-form" phx-submit="rename" class="flex flex-col sm:flex-row sm:items-end gap-2 my-3">
        <div>
          <label class="text-xs text-gray-500 block mb-1">Name</label>
          <input type="text" name="name" value={@agent.name} required
            class="w-full sm:w-auto bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <div>
          <label class="text-xs text-gray-500 block mb-1">Slug</label>
          <input type="text" name="slug" value={@agent.slug} required disabled={@agent.slug == "default"}
            class="w-full sm:w-auto bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <button type="submit" class="self-start sm:self-auto text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Save</button>
        <span class="text-xs text-gray-500 sm:pb-2">Keys, workers and runs follow by id. Definition pushes must use the new slug.</span>
      </form>
      <%= if @rename_error do %>
        <div class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mb-3 text-xs"><%= @rename_error %></div>
      <% end %>
    <% end %>
    <p class="text-xs text-gray-500 mb-6">
      <%= @entry_points %> entry <%= if @entry_points == 1, do: "point", else: "points" %>
      · <%= @subagents %> <%= if @subagents == 1, do: "subagent", else: "subagents" %>
      · <.link navigate={"/subagents?agent=#{@agent.slug}&subagents=1"} class="hover:text-gray-700 dark:hover:text-gray-400">list subagents &rarr;</.link>
    </p>

    <%= if @paused do %>
      <div id="paused-banner" class="bg-yellow-50 dark:bg-yellow-900/30 border border-yellow-300 dark:border-yellow-800 text-yellow-800 dark:text-yellow-300 px-3 py-2 rounded mb-4 text-xs leading-5">
        <%= cond do %>
        <% @agent.paused_reason == "budget_exceeded" -> %>
          Paused <.local_time id="paused-at" at={@agent.paused_at} /> because it reached a spend cap.
          <%= if @agent.paused_until do %>It resumes on its own <.local_time id="paused-until" at={@agent.paused_until} />.<% end %>
        <% @agent.paused_reason in [nil, "manual"] -> %>
          Paused <.local_time id="paused-at" at={@agent.paused_at} />.
        <% true -> %>
          Paused <.local_time id="paused-at" at={@agent.paused_at} />: <%= String.replace(@agent.paused_reason, "_", " ") %>.
        <% end %>
        Triggers don't fire and new runs are refused.
        <%= if @held > 0 do %><%= @held %> hook <%= if @held == 1, do: "message is", else: "messages are" %> waiting.<% end %>
        Hook and connection messages are delivered on resume.
      </div>
    <% end %>

    <%= if @notice do %>
      <div class="bg-yellow-50 dark:bg-yellow-900/30 border border-yellow-300 dark:border-yellow-800 text-yellow-800 dark:text-yellow-300 px-3 py-1.5 rounded mb-4 text-xs"><%= @notice %></div>
    <% end %>

    <%= cond do %>
    <% @graph.nodes == [] and @agent.archived_at -> %>
      <p class="text-sm text-gray-500">Archived, with its subagents. Restore it to bring them back.</p>
    <% @graph.nodes == [] -> %>
      <p class="text-sm text-gray-500">No subagents yet. Push a definition with <code>PUT /api/v2/agents/{@agent.slug}</code>.</p>
    <% true -> %>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-2 sm:p-4 mb-3">
        <.subagent_graph graph={@graph} id="agent-graph" activity={@activity} live_edges={@live_edges} />
      </div>
      <.graph_legend />
    <% end %>

    <.goals_section :if={@goals != []} goals={@goals} agent={@agent} subagent_names={@subagent_names} />

    <.spend_section agent={@agent} usage={@usage} editing={@editing_caps} error={@caps_error} />

    <.workers_section agent={@agent} workers={@workers} editing={@editing_workers} />

    <.model_keys_section agent={@agent} keys={@model_keys} adding={@adding_key} error={@key_error} />

    <.asks_section :if={@doors != [] or @incoming != [] or @outgoing != [] or @others != []} doors={@doors} incoming={@incoming} outgoing={@outgoing} others={@others} error={@grant_error} />

    <.tools_section :if={@tools.packs != [] or @tools.open != []} tools={@tools} agent={@agent} />

    <%= if @archived != [] do %>
      <div id="archived-subagents" class="mt-8">
        <h2 class="section-title">Archived subagents</h2>
        <div class="space-y-1">
          <%= for sub <- @archived do %>
            <.link navigate={"/subagents/#{sub.id}"}
              class="flex flex-wrap items-center gap-x-3 gap-y-0.5 border border-dashed border-gray-300 dark:border-gray-700 rounded px-3 py-2 opacity-70 hover:opacity-100">
              <span class="font-mono text-sm text-gray-700 dark:text-gray-300"><%= sub.name %></span>
              <span class="ml-auto text-xs text-gray-500">archived <.local_time id={"archived-sub-#{sub.id}"} at={sub.archived_at} /></span>
            </.link>
          <% end %>
        </div>
      </div>
    <% end %>

    <div id="agent-live" class="mt-8">
      <h2 class="section-title flex items-center gap-2">
        Running now
        <span class="w-1.5 h-1.5 rounded-full bg-green-500 animate-pulse-dot" title="live"></span>
      </h2>
      <%= if @active_runs == [] do %>
        <p class="text-xs text-gray-500">Nothing running. Runs show up here, and on the graph, as they start.</p>
      <% else %>
        <div class="space-y-1">
          <%= for run <- @active_runs do %>
            <.link navigate={"/subagents/#{run.subagent_id}/runs/#{run.id}"} data-run={run.id}
              class="flex flex-wrap items-center gap-x-3 gap-y-0.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 hover:border-gray-300 dark:hover:border-gray-700">
              <span class={["w-2 h-2 rounded-full animate-pulse-dot shrink-0", if(run.status == "waiting", do: "bg-yellow-400", else: "bg-blue-400")]}></span>
              <span class="font-mono text-sm text-gray-900 dark:text-white whitespace-nowrap"><%= run.subagent && run.subagent.name %></span>
              <span class="font-mono text-xs text-gray-500 whitespace-nowrap">Run #<%= run.id %> · <%= run.status %></span>
              <%= if cause = Story.cause_id(run) do %>
                <span class="text-xs text-gray-500">from run #<%= cause %></span>
              <% end %>
              <span class="ml-auto text-xs text-gray-500"><.local_time id={"agent-run-#{run.id}-at"} at={run.inserted_at} format="time" /></span>
            </.link>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  @impl true
  def handle_event("toggle_rename", _params, socket) do
    {:noreply, assign(socket, renaming: !socket.assigns.renaming, rename_error: nil)}
  end

  def handle_event("rename", params, socket) do
    %{account: account, agent: agent} = socket.assigns

    case Agents.update_agent(account.id, agent.id, Map.take(params, ["name", "slug"])) do
      {:ok, updated} when updated.slug != agent.slug ->
        {:noreply, push_navigate(socket, to: "/agents/#{updated.slug}")}

      {:ok, updated} ->
        {:noreply, assign(socket, agent: updated, page_title: updated.name, renaming: false, rename_error: nil)}

      {:error, %Ecto.Changeset{} = cs} ->
        msg = cs |> Ecto.Changeset.traverse_errors(fn {m, _} -> m end) |> Enum.map_join("; ", fn {k, v} -> "#{k}: #{Enum.join(v, ", ")}" end)
        {:noreply, assign(socket, rename_error: msg)}

      {:error, _} ->
        {:noreply, assign(socket, rename_error: "The default agent keeps its slug.")}
    end
  end

  def handle_event("pause", _params, socket) do
    {:ok, agent} = Norns.Agents.Control.pause(socket.assigns.agent)
    {:noreply, socket |> assign(agent: agent) |> load()}
  end

  def handle_event("resume", _params, socket) do
    {:ok, agent} = Norns.Agents.Control.resume(socket.assigns.agent)
    {:noreply, socket |> assign(agent: agent) |> load()}
  end

  def handle_event("toggle_workers", _params, socket) do
    {:noreply, assign(socket, editing_workers: !socket.assigns.editing_workers)}
  end

  def handle_event("save_workers", %{"workers" => mode}, socket) do
    %{account: account, agent: agent} = socket.assigns

    case Agents.update_agent(account.id, agent.id, %{"workers" => mode}) do
      {:ok, agent} ->
        # The registry hears of the switch by cast; read the workers again
        # once it has.
        Process.send_after(self(), :refresh, 200)
        {:noreply, socket |> assign(agent: agent, editing_workers: false) |> load()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_key", _params, socket) do
    {:noreply, assign(socket, adding_key: !socket.assigns.adding_key, key_error: nil)}
  end

  def handle_event("save_key", %{"provider" => provider, "key" => key}, socket) do
    case Agents.ModelKeys.save_key(socket.assigns.agent, provider, String.trim(key)) do
      {:ok, agent} ->
        {:noreply, socket |> assign(agent: agent, adding_key: false, key_error: nil) |> load()}

      {:error, error} ->
        {:noreply, assign(socket, key_error: key_error(error))}
    end
  end

  def handle_event("remove_key", %{"provider" => provider}, socket) do
    case Agents.ModelKeys.put(socket.assigns.agent, %{provider => nil}) do
      {:ok, agent} -> {:noreply, socket |> assign(agent: agent) |> load()}
      {:error, error} -> {:noreply, assign(socket, key_error: key_error(error))}
    end
  end

  def handle_event("toggle_caps", _params, socket) do
    {:noreply, assign(socket, editing_caps: !socket.assigns.editing_caps, caps_error: nil)}
  end

  def handle_event("save_caps", params, socket) do
    attrs = %{hourly_cap_usd: params["hourly"], daily_cap_usd: params["daily"]}

    case socket.assigns.agent |> Agents.Agent.caps_changeset(attrs) |> Norns.Repo.update() do
      {:ok, agent} ->
        {:noreply, socket |> assign(agent: agent, editing_caps: false, caps_error: nil, grant_error: nil) |> load()}

      {:error, cs} ->
        msg = cs |> Ecto.Changeset.traverse_errors(fn {m, _} -> m end) |> Enum.map_join("; ", fn {k, v} -> "#{cap_label(k)} #{Enum.join(v, ", ")}" end)
        {:noreply, assign(socket, caps_error: msg)}
    end
  end

  def handle_event("add_grant", %{"from" => from, "door" => door}, socket) do
    case Grants.create(socket.assigns.agent, from, door, %{created_by: "dashboard"}) do
      {:ok, _grant} ->
        {:noreply, socket |> assign(grant_error: nil) |> load()}

      {:error, errors} ->
        msg = Enum.map_join(errors, "; ", fn {_k, v} -> Enum.join(List.wrap(v), ", ") end)
        {:noreply, assign(socket, grant_error: msg)}
    end
  end

  def handle_event("revoke_grant", %{"id" => id}, socket) do
    Grants.revoke(socket.assigns.agent, id)
    {:noreply, load(socket)}
  end

  def handle_event("restore", _params, socket) do
    %{account: account, agent: agent} = socket.assigns

    case Agents.restore_agent(account.id, agent.id) do
      {:ok, %{agent: agent, skipped: skipped}} ->
        notice = if skipped == [], do: nil, else: "These names are taken by live subagents, so they stay archived: #{Enum.join(skipped, ", ")}"
        {:noreply, socket |> assign(agent: agent, notice: notice) |> load()}

      {:error, %Ecto.Changeset{errors: [{_field, {message, _}} | _]}} ->
        {:noreply, assign(socket, notice: message)}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:run_activity, _}, %{assigns: %{refresh_queued: true}} = socket), do: {:noreply, socket}

  def handle_info({:run_activity, _}, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, assign(socket, refresh_queued: true)}
  end

  def handle_info({:agent_control, _id}, socket) do
    %{account: account, agent: agent} = socket.assigns
    {:noreply, socket |> assign(agent: Agents.get_agent(account.id, agent.id)) |> load()}
  end

  def handle_info({:goal_updated, _id}, socket), do: {:noreply, load(socket)}

  def handle_info(:refresh, socket), do: {:noreply, socket |> assign(refresh_queued: false) |> load()}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # The graph is reloaded too: a first launch turns a dashed edge solid.
  defp load(socket) do
    %{account: account, agent: agent} = socket.assigns
    graph = Graph.for_agent(account.id, agent.id)
    active = Runs.active_runs(account.id, agent.id)

    paused = Norns.Agents.Control.paused?(agent)

    assign(socket,
      paused: paused,
      held: if(paused, do: Norns.Agents.Control.held_count(agent), else: 0),
      usage: Norns.Agents.Control.usage(agent, all: true),
      workers: serving_workers(account.id, agent.id),
      model_keys: model_keys(account.id, agent),
      archived: Norns.Subagents.list_archived(account.id, agent.id),
      graph: graph,
      entry_points: Enum.count(graph.nodes, &(&1.role == "entry_point")),
      subagents: Enum.count(graph.nodes, &(&1.role == "subagent")),
      doors: Definition.doors(agent.id),
      incoming: Grants.list_incoming(agent),
      outgoing: Grants.list_outgoing(agent),
      others: Enum.reject(Agents.list_agents(account.id), &(&1.id == agent.id)),
      goals: Norns.Goals.list_goals(account.id, agent_id: agent.id, limit: 20),
      subagent_names: Map.new(graph.nodes, &{&1.subagent.id, &1.subagent.name}),
      active_runs: active,
      activity: activity(active),
      live_edges: live_edges(active)
    )
  end

  defp activity(runs) do
    runs
    |> Enum.group_by(& &1.subagent_id)
    |> Map.new(fn {subagent_id, runs} ->
      {subagent_id, %{running: Enum.count(runs, &(&1.status == "running")), waiting: Enum.count(runs, &(&1.status == "waiting"))}}
    end)
  end

  # A running run lights the edge from the subagent of the run that caused it.
  defp live_edges(runs) do
    causes = runs |> Enum.filter(&(&1.status == "running")) |> Enum.map(&{Story.cause_id(&1), &1.subagent_id}) |> Enum.reject(&is_nil(elem(&1, 0)))
    ids = Enum.map(causes, &elem(&1, 0))
    subagent_of = if ids == [], do: %{}, else: Map.new(Norns.Repo.all(from r in Run, where: r.id in ^ids, select: {r.id, r.subagent_id}))

    for {cause, to} <- causes, from = subagent_of[cause], into: MapSet.new(), do: {from, to}
  end

  attr :goals, :list, required: true
  attr :agent, :map, required: true
  attr :subagent_names, :map, required: true

  # What the subagents are working toward (Norns.Goals), open ones first.
  defp goals_section(assigns) do
    assigns = assign(assigns, goals: Enum.sort_by(assigns.goals, &(!Norns.Goals.Goal.open?(&1))))

    ~H"""
    <div id="agent-goals" class="mt-8">
      <h2 class="section-title">Goals</h2>
      <div class="space-y-1">
        <%= for goal <- @goals do %>
          <.link navigate={"/agents/#{@agent.slug}/goals/#{goal.id}"} id={"goal-#{goal.id}"}
            class="flex flex-wrap items-center gap-x-3 gap-y-0.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 hover:border-gray-300 dark:hover:border-gray-700">
            <.goal_status status={goal.status} />
            <span class="text-sm text-gray-900 dark:text-white"><%= goal.title %></span>
            <span class="font-mono text-xs text-gray-500"><%= @subagent_names[goal.subagent_id] %></span>
            <span class="ml-auto flex flex-wrap gap-x-3 text-xs text-gray-500">
              <%= if goal.metric do %>
                <span><%= goal.metric["name"] %>: <%= fmt_value(goal.metric_value) %><%= if goal.metric["target"], do: " / #{fmt_value(goal.metric["target"])}" %></span>
              <% end %>
              <span><%= Enum.count(goal.milestones, &(&1.status == "done")) %>/<%= Enum.count(goal.milestones, &(&1.status != "dropped")) %> milestones</span>
              <%= if (waiting = Enum.count(goal.milestones, &(&1.status == "awaiting_approval"))) > 0 do %>
                <span class="text-yellow-700 dark:text-yellow-400"><%= waiting %> awaiting your approval</span>
              <% end %>
              <%= if goal.deadline do %><span>due <.local_time id={"goal-#{goal.id}-due"} at={goal.deadline} format="date" /></span><% end %>
            </span>
          </.link>
        <% end %>
      </div>
    </div>
    """
  end

  attr :status, :string, required: true

  def goal_status(assigns) do
    ~H"""
    <span class={[
      "text-xs px-2 py-0.5 rounded whitespace-nowrap",
      case @status do
        "active" -> "bg-blue-100 dark:bg-blue-900/40 text-blue-800 dark:text-blue-300"
        "paused" -> "bg-yellow-100 dark:bg-yellow-900/40 text-yellow-800 dark:text-yellow-300"
        "done" -> "bg-green-100 dark:bg-green-900/40 text-green-800 dark:text-green-300"
        "missed" -> "bg-red-100 dark:bg-red-900/40 text-red-800 dark:text-red-300"
        _ -> "bg-gray-200 dark:bg-gray-800 text-gray-600 dark:text-gray-400"
      end
    ]}><%= @status %></span>
    """
  end

  @doc false
  def fmt_value(nil), do: "–"
  def fmt_value(v) when is_float(v) and v == trunc(v), do: v |> trunc() |> Integer.to_string()
  def fmt_value(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 2)
  def fmt_value(v), do: to_string(v)

  attr :agent, :map, required: true
  attr :usage, :list, required: true
  attr :editing, :boolean, default: false
  attr :error, :string, default: nil

  # This UTC hour's and today's spend against the caps. At a cap, the run
  # making the next LLM call fails and the Agent pauses until the window ends.
  defp spend_section(assigns) do
    ~H"""
    <div id="agent-spend" class="mt-8">
      <h2 class="section-title">
        Spend
        <button id="edit-caps" phx-click="toggle_caps" class="ml-1 text-xs font-normal underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">set caps</button>
        <.link navigate={"/costs?agent_id=#{@agent.id}"} class="ml-1 text-xs font-normal underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">costs &rarr;</.link>
      </h2>
      <div class="grid grid-cols-1 sm:grid-cols-2 gap-2 max-w-xl">
        <div :for={u <- @usage} id={"spend-#{u.window}"} class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2">
          <div class="stat-label"><%= if u.window == :hourly, do: "This hour (UTC)", else: "Today (UTC)" %></div>
          <div class="flex items-baseline gap-1.5 mt-0.5">
            <span class="stat-value !text-lg font-semibold">$<%= money(u.spent) %></span>
            <span class="text-xs text-gray-500"><%= if u.cap, do: "of $#{money(u.cap)} cap", else: "no cap" %></span>
          </div>
          <div :if={u.cap} class="mt-1.5 h-1.5 bg-gray-200 dark:bg-gray-800 rounded overflow-hidden">
            <div class={["h-full rounded", bar_color(u)]} style={"width: #{bar_pct(u)}%"}></div>
          </div>
          <div :if={u.unpriced != []} class="mt-1 text-xs text-yellow-700 dark:text-yellow-500">
            Not counted: <%= Enum.map_join(u.unpriced, ", ", & &1.model) %> (no price)
          </div>
        </div>
      </div>
      <form :if={@editing} id="caps-form" phx-submit="save_caps" class="flex flex-col sm:flex-row sm:items-end gap-2 mt-3">
        <div>
          <label class="text-xs text-gray-500 block mb-1">Hourly cap (USD)</label>
          <input type="number" name="hourly" step="0.01" min="0" value={@agent.hourly_cap_usd && Decimal.to_string(@agent.hourly_cap_usd, :normal)} placeholder="none"
            class="w-full sm:w-32 bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <div>
          <label class="text-xs text-gray-500 block mb-1">Daily cap (USD)</label>
          <input type="number" name="daily" step="0.01" min="0" value={@agent.daily_cap_usd && Decimal.to_string(@agent.daily_cap_usd, :normal)} placeholder="none"
            class="w-full sm:w-32 bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <button type="submit" class="self-start sm:self-auto text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Save</button>
        <span class="text-xs text-gray-500 sm:pb-2">Leave blank for no cap. At a cap, the Agent pauses until the hour or day ends.</span>
      </form>
      <div :if={@error} class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mt-2 text-xs"><%= @error %></div>
    </div>
    """
  end

  attr :agent, :map, required: true
  attr :workers, :list, required: true
  attr :editing, :boolean, default: false

  # Who serves its runs: its own workers only, or the account's shared
  # workers too (`Norns.Workers.WorkerRegistry`), and which are connected.
  defp workers_section(assigns) do
    assigns = assign(assigns, :llm?, Enum.any?(assigns.workers, &(:llm in &1.capabilities)))

    ~H"""
    <div id="agent-workers" class="mt-8">
      <h2 class="section-title">
        Workers
        <button id="edit-workers" phx-click="toggle_workers" class="ml-1 text-xs font-normal underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">change</button>
      </h2>
      <p id="workers-mode" class="text-xs text-gray-500 mb-2">
        <%= if @agent.workers == "shared" do %>
          Shared: the account's shared workers serve its runs, along with any worker of its own. Each subagent gets only the tools it lists.
        <% else %>
          Own: only workers whose key names this Agent, or that serve every Agent, get its runs.
        <% end %>
      </p>
      <form :if={@editing} id="workers-form" phx-submit="save_workers" class="flex flex-col gap-1.5 mb-3 text-sm text-gray-700 dark:text-gray-300">
        <label class="flex items-center gap-2">
          <input type="radio" name="workers" value="own" checked={@agent.workers == "own"} /> Own workers only
        </label>
        <label class="flex items-center gap-2">
          <input type="radio" name="workers" value="shared" checked={@agent.workers == "shared"} /> Shared workers too
        </label>
        <button type="submit" class="self-start text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded mt-1">Save</button>
      </form>
      <div class="flex flex-wrap gap-2">
        <span :for={w <- @workers} data-worker={w.worker_id}
          class="inline-flex items-center gap-1.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-2.5 py-1 text-xs">
          <span class="w-1.5 h-1.5 rounded-full bg-green-500"></span>
          <span class="font-mono text-gray-900 dark:text-white"><%= w.worker_id %></span>
          <span class="text-gray-500"><%= Enum.map_join(w.capabilities, ", ", &to_string/1) %></span>
          <span :if={w.shared} class="bg-blue-50 dark:bg-blue-900/40 text-blue-700 dark:text-blue-300 px-1.5 rounded">shared</span>
        </span>
      </div>
      <div :if={not @llm?} id="no-llm-worker" class="bg-yellow-50 dark:bg-yellow-900/30 border border-yellow-300 dark:border-yellow-800 text-yellow-800 dark:text-yellow-300 px-3 py-1.5 rounded mt-2 text-xs">
        No connected worker serves its model calls, so its runs wait at the first one.
        <%= if @agent.workers == "own" do %>Connect a worker on a key for this Agent, or switch it to shared workers.<% end %>
      </div>
    </div>
    """
  end

  # The Agent's own model keys, by provider, with the credential behind
  # each (nil when it was deleted since).
  defp model_keys(account_id, agent) do
    (agent.model_keys || %{})
    |> Enum.sort()
    |> Enum.map(fn {provider, name} -> %{provider: provider, name: name, credential: Norns.Credentials.get_credential(account_id, name)} end)
  end

  defp key_error(errors) when is_list(errors), do: Enum.join(errors, "; ")

  defp key_error(%Ecto.Changeset{} = cs) do
    cs |> Ecto.Changeset.traverse_errors(fn {m, _} -> m end) |> Enum.map_join("; ", fn {k, v} -> "#{k} #{Enum.join(v, ", ")}" end)
  end

  defp key_error(message) when is_binary(message), do: message
  defp key_error(other), do: inspect(other)

  attr :agent, :map, required: true
  attr :keys, :list, required: true
  attr :adding, :boolean, default: false
  attr :error, :string, default: nil

  # Bring your own key (`Norns.Agents.ModelKeys`): the Agent's model calls go
  # out on its own key, through the gateway, so workers never hold it.
  defp model_keys_section(assigns) do
    ~H"""
    <div id="agent-model-keys" class="mt-8">
      <h2 class="section-title">
        Model keys
        <button id="add-model-key" phx-click="toggle_key" class="ml-1 text-xs font-normal underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">add key</button>
      </h2>
      <p class="text-xs text-gray-500 mb-2">
        <%= if @keys == [] do %>
          None. Its model calls use the workers' own keys. Add a key to bill this Agent's model calls to your own provider account.
        <% else %>
          Model calls for these providers go out on this Agent's own key. Workers get a stand-in; Norns sends the key only to the provider.
        <% end %>
      </p>
      <div :if={@keys != []} class="space-y-1 max-w-xl">
        <div :for={k <- @keys} id={"model-key-#{k.provider}"}
          class="flex flex-wrap items-center gap-x-3 gap-y-0.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2">
          <span class="text-sm text-gray-900 dark:text-white"><%= provider_label(k.provider) %></span>
          <span class="font-mono text-xs text-gray-500"><%= k.name %></span>
          <%= cond do %>
          <% is_nil(k.credential) -> %>
            <span class="text-xs text-red-600 dark:text-red-400">credential deleted</span>
          <% k.credential.last_used_at -> %>
            <span class="text-xs text-gray-500">used <.local_time id={"model-key-#{k.provider}-used"} at={k.credential.last_used_at} /></span>
          <% true -> %>
            <span class="text-xs text-gray-500">not used yet</span>
          <% end %>
          <button phx-click="remove_key" phx-value-provider={k.provider}
            data-confirm={"Stop using this key for #{provider_label(k.provider)}? The credential stays on the Credentials page."}
            class="ml-auto text-xs underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">remove</button>
        </div>
      </div>
      <form :if={@adding} id="model-key-form" phx-submit="save_key" class="flex flex-col sm:flex-row sm:items-end gap-2 mt-3">
        <div>
          <label class="text-xs text-gray-500 block mb-1">Provider</label>
          <select name="provider" class="w-full sm:w-auto bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
            <option :for={p <- Norns.Agents.ModelKeys.providers() |> Map.keys() |> Enum.sort()} value={p}><%= provider_label(p) %></option>
          </select>
        </div>
        <div class="sm:flex-1 sm:max-w-sm">
          <label class="text-xs text-gray-500 block mb-1">API key</label>
          <input type="password" name="key" required autocomplete="off" placeholder="sk-..."
            class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm font-mono text-gray-900 dark:text-white" />
        </div>
        <button type="submit" class="self-start sm:self-auto text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Save</button>
      </form>
      <p :if={@adding} class="text-xs text-gray-500 mt-1.5">Stored encrypted, sent only to the provider's API, and never shown again. Saving again replaces it.</p>
      <div :if={@error} class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mt-2 text-xs"><%= @error %></div>
    </div>
    """
  end

  defp provider_label("anthropic"), do: "Anthropic"
  defp provider_label("openai"), do: "OpenAI"
  defp provider_label("openrouter"), do: "OpenRouter"
  defp provider_label("xai"), do: "xAI"
  defp provider_label("deepseek"), do: "DeepSeek"
  defp provider_label("mistral"), do: "Mistral"
  defp provider_label(other), do: other

  # The connected workers that take this Agent's runs.
  defp serving_workers(account_id, agent_id) do
    account_id
    |> Norns.Workers.WorkerRegistry.connected_workers()
    |> Enum.filter(fn w -> w.agents == :all or agent_id in w.agents end)
    |> Enum.sort_by(&{&1.shared, &1.worker_id})
  end

  defp money(d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)

  defp bar_pct(%{spent: spent, cap: cap}) do
    pct = spent |> Decimal.div(cap) |> Decimal.mult(100) |> Decimal.to_float()
    pct |> min(100.0) |> Float.round(1)
  end

  defp bar_color(u) do
    pct = bar_pct(u)

    cond do
      pct >= 100 -> "bg-red-500"
      pct >= 80 -> "bg-yellow-500"
      true -> "bg-green-500"
    end
  end

  defp cap_label(:hourly_cap_usd), do: "hourly cap"
  defp cap_label(:daily_cap_usd), do: "daily cap"
  defp cap_label(other), do: to_string(other)

  attr :doors, :list, required: true
  attr :incoming, :list, required: true
  attr :outgoing, :list, required: true
  attr :others, :list, required: true
  attr :error, :string, default: nil

  # Doors: the subagents other Agents' ask_agent reaches. Who may ask (each
  # grant names the asking Agent and one door), and whom this Agent may ask.
  defp asks_section(assigns) do
    ~H"""
    <div id="agent-asks" class="mt-8">
      <h2 class="section-title">Other agents</h2>
      <p class="text-xs text-gray-500 mb-2">
        <%= if @doors == [] do %>
          No doors. Declare <code>doors</code> in the definition to let other agents ask this one.
        <% else %>
          Doors:
          <span :for={{d, i} <- Enum.with_index(@doors)} class="whitespace-nowrap"><span class="text-gray-900 dark:text-white font-medium"><%= d["name"] %></span> &rarr; <%= d["subagent"] %><span :if={i < length(@doors) - 1}>, </span></span>
        <% end %>
      </p>

      <div class="grid grid-cols-1 sm:grid-cols-2 gap-3 max-w-3xl">
        <div id="grants-in" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2">
          <div class="stat-label mb-1">May ask this agent, or get its events</div>
          <p :if={@incoming == []} class="text-xs text-gray-500">Nobody yet.</p>
          <div :for={g <- @incoming} id={"grant-#{g.id}"} class="flex flex-wrap items-center gap-x-2 text-sm py-0.5">
            <.link navigate={"/agents/#{g.from_agent.slug}"} class="text-gray-900 dark:text-white hover:underline"><%= g.from_agent.name %></.link>
            <span class="text-xs text-gray-500"><%= grant_label(g.door) %></span>
            <span :if={g.expires_at} class="text-xs text-gray-500">until <.local_time id={"grant-#{g.id}-exp"} at={g.expires_at} /></span>
            <button phx-click="revoke_grant" phx-value-id={g.id} data-confirm={"Revoke #{g.from_agent.name}: #{grant_label(g.door)}?"}
              class="ml-auto text-xs text-red-600 hover:text-red-700">revoke</button>
          </div>
          <form :if={@others != []} id="grant-form" phx-submit="add_grant" class="flex flex-wrap items-center gap-2 mt-2 pt-2 border-t border-gray-200 dark:border-gray-800">
            <select name="from" class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white">
              <option :for={a <- @others} value={a.slug}><%= a.name %></option>
            </select>
            <select name="door" class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white">
              <option :for={d <- @doors} value={d["name"]}>asks at <%= d["name"] %></option>
              <option value="events">gets its events</option>
            </select>
            <button type="submit" class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-1 rounded">Grant</button>
          </form>
        </div>

        <div id="grants-out" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2">
          <div class="stat-label mb-1">This agent may ask, or gets events from</div>
          <p :if={@outgoing == []} class="text-xs text-gray-500">No other agent has granted it access.</p>
          <div :for={g <- @outgoing} class="flex flex-wrap items-center gap-x-2 text-sm py-0.5">
            <.link navigate={"/agents/#{g.to_agent.slug}"} class="text-gray-900 dark:text-white hover:underline"><%= g.to_agent.name %></.link>
            <span class="text-xs text-gray-500"><%= grant_label(g.door) %></span>
            <span :if={g.expires_at} class="text-xs text-gray-500">until <.local_time id={"grant-out-#{g.id}-exp"} at={g.expires_at} /></span>
          </div>
        </div>
      </div>
      <div :if={@error} class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mt-2 text-xs max-w-3xl"><%= @error %></div>
      <p class="text-xs text-gray-500 mt-2">
        A subagent asks with the <code>ask_agent</code> built-in and publishes with <code>publish</code>; it gets each only by naming it in <code>builtins</code>. The door's run acts for whoever the asking run acts for. An agent with "gets its events" can subscribe to this agent's events with an event trigger; see <.link navigate="/events" class="underline">events</.link>.
      </p>
    </div>
    """
  end

  defp grant_label("events"), do: "gets its events"
  defp grant_label(door), do: "asks at #{door}"

  attr :tools, :map, required: true
  attr :agent, :map, required: true

  defp tools_section(assigns) do
    ~H"""
    <div id="agent-tools" class="mt-8">
      <h2 class="section-title">
        Tools <.link navigate={"/tools?agent_id=#{@agent.id}"} class="ml-1 text-xs font-normal underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">where they come from &rarr;</.link>
      </h2>
      <p :if={@tools.open != []} id="open-subagents" class="text-xs text-gray-500 mb-2">
        <span class="text-gray-700 dark:text-gray-300"><%= Enum.join(@tools.open, ", ") %></span>
        <%= if length(@tools.open) == 1, do: "has no tool allowlist, so it is", else: "have no tool allowlist, so they are" %>
        offered every tool this agent's workers serve.
      </p>
      <div class="sm:overflow-x-auto">
        <table class="block sm:table w-full sm:min-w-[40rem] sm:table-fixed text-xs text-left">
          <thead class="hidden sm:table-header-group text-gray-500 border-b border-gray-200 dark:border-gray-800">
            <tr>
              <th class="py-1 pr-4 font-normal w-52">Pack</th>
              <th class="py-1 pr-4 font-normal">Tools</th>
              <th class="py-1 font-normal w-56">Offered to</th>
            </tr>
          </thead>
          <tbody class="block sm:table-row-group text-gray-900 dark:text-white">
            <tr :for={p <- @tools.packs} id={"agent-pack-#{p.pack || "none"}"} class="block sm:table-row py-1.5 sm:py-0 border-b border-gray-100 dark:border-gray-900 align-top">
              <td class="block sm:table-cell sm:py-1.5 sm:pr-4">
                <.link navigate={"/tools/packs/#{p.pack || "_none"}?agent_id=#{@agent.id}"} class="font-medium hover:underline"><%= p.pack || "no pack" %></.link>
                <span :if={p.missing?} class="block mt-0.5 text-red-700 dark:text-red-500">no worker serves this pack</span>
                <span :if={not_live(p.tools) > 0} class="block mt-0.5 text-yellow-700 dark:text-yellow-500"><%= not_live(p.tools) %> without a live worker</span>
              </td>
              <td class="block sm:table-cell mt-1 sm:mt-0 sm:py-1.5 sm:pr-4 leading-5">
                <span :for={{t, i} <- Enum.with_index(p.tools)} class="inline-block whitespace-nowrap mr-1" title={tool_title(t)}><span class={"inline-block w-1.5 h-1.5 rounded-full mr-1 align-middle #{tool_dot(t.status)}"}></span><%= if t.status == :missing do %><span class="text-red-700 dark:text-red-500"><%= t.name %></span><% else %><.link navigate={"/tools/#{t.name}?agent_id=#{@agent.id}"} class="hover:underline"><%= t.name %></.link><% end %><span :if={i < length(p.tools) - 1} class="text-gray-400">,</span></span>
              </td>
              <td class="block sm:table-cell mt-1 sm:mt-0 sm:py-1.5 text-gray-600 dark:text-gray-400"><span class="sm:hidden text-gray-500">offered to </span><%= Enum.join(p.subagents, ", ") %></td>
            </tr>
          </tbody>
        </table>
      </div>
      <p class="text-xs text-gray-500 mt-2">
        Green: a worker serving it is connected. Grey: its worker is asleep and wakes on a call. Red: no worker serving it has been seen lately, or none ever registered it.
      </p>
    </div>
    """
  end

  defp not_live(tools), do: Enum.count(tools, &(&1.status != :live))

  defp tool_dot(:live), do: "bg-green-500"
  defp tool_dot(:asleep), do: "bg-gray-400"
  defp tool_dot(_), do: "bg-red-500"

  defp tool_title(%{status: :missing}), do: "Allowed, but no worker of this agent has registered it"
  defp tool_title(%{status: :live}), do: "Served by a connected worker"
  defp tool_title(%{status: :asleep}), do: "Its worker is asleep"
  defp tool_title(%{status: :gone}), do: "Its workers have gone"

  defp graph_legend(assigns) do
    ~H"""
    <p class="text-xs text-gray-500">
      Solid arrows are launches that happened (&times; count). Dashed arrows are allowed by the
      launcher's allowlist but never used. A subagent something may launch, or has, is a sub-agent; set
      <code>role</code> on the subagent to pin it.
    </p>
    """
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
