defmodule NornsWeb.RunLive do
  use NornsWeb, :live_view

  alias Norns.Runs
  alias Norns.Runs.{Caller, Story}
  alias Norns.Runtime.Content

  # Other runs of the story report every step; reload it at most this often.
  @story_refresh_ms 250

  @impl true
  # The same page serves /runs/:id and /subagents/:subagent/runs/:id (the segment
  # is not `subagent_id`, which /runs/:id carries as the runs list's filter). Which one
  # you came in on decides where the back link goes: the runs list, or the
  # subagent the run belongs to.
  def mount(%{"id" => id} = params, session, socket) do
    case load_account(session) do
      {:ok, account} ->
        run = Runs.get_run!(id) |> Norns.Repo.preload(:subagent)
        subagent_id = params["subagent"]

        cond do
          run.account_id != account.id ->
            {:ok, push_navigate(socket, to: "/")}

          subagent_id && subagent_id != to_string(run.subagent_id) ->
            {:ok, push_navigate(socket, to: "/subagents/#{run.subagent_id}/runs/#{run.id}")}

          true ->
            events = Runs.list_events(run.id)

            if connected?(socket) && run.status == "running" do
              Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{run.subagent_id}")
            end

            # The story spans the agent's subagents; new runs join it as they start.
            if connected?(socket) && run.agent_id do
              Phoenix.PubSub.subscribe(Norns.PubSub, Runs.agent_topic(run.agent_id))
            end

            {:ok,
             socket
             |> assign(
             account: account,
             current_account: account,
             subagent: run.subagent,
             page_title: "Run ##{run.id} · #{subagent_label(run.subagent)}",
             from_subagent?: subagent_id != nil,
             runs_path: runs_path(params),
             story_queued: false
           )
             |> assign_run(run, events)}
        end

      :error ->
        {:ok, push_navigate(assign(socket, current_account: nil), to: "/")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <nav id="run-breadcrumbs" class="mb-6 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-gray-500">
      <%= if @from_subagent? do %>
        <.link navigate="/" class="hover:text-gray-700 dark:hover:text-gray-400">agents</.link>
        <span class="text-gray-400 dark:text-gray-700">/</span>
        <.link id="run-back" navigate={"/subagents/#{@run.subagent_id}"} class="hover:text-gray-700 dark:hover:text-gray-400"><%= subagent_label(@subagent) %></.link>
      <% else %>
        <.link id="run-back" navigate={@runs_path} class="hover:text-gray-700 dark:hover:text-gray-400">runs</.link>
      <% end %>
      <%= if @run.parent_run_id do %>
        <span class="text-gray-400 dark:text-gray-700">/</span>
        <.link navigate={"/runs/#{@run.parent_run_id}"} class="hover:text-gray-700 dark:hover:text-gray-400"><%= if (@run.origin || %{})["kind"] == "ask", do: "asked by", else: "launched by" %> run #<%= @run.parent_run_id %></.link>
      <% end %>
      <span class="text-gray-400 dark:text-gray-700">/</span>
      <span class="text-gray-700 dark:text-gray-300">Run #<%= @run.id %></span>
    </nav>

    <div class="flex flex-wrap items-center gap-x-3 gap-y-2 mb-6">
      <span class={["w-2.5 h-2.5 rounded-full", run_status_color(@run.status)]}></span>
      <h1 class="text-xl font-bold text-gray-900 dark:text-white">Run #<%= @run.id %></h1>
      <span class="text-xs text-gray-500"><%= @run.status %></span>
      <%= if @run.superseded_by_run_id do %>
        <.link id="run-superseded-by" navigate={run_path(@socket, %{@run | id: @run.superseded_by_run_id})} class="text-xs text-blue-600 dark:text-blue-400 hover:underline">by run #<%= @run.superseded_by_run_id %></.link>
      <% end %>
      <%= if supersedes = @run.input["supersedes_run_id"] do %>
        <.link id="run-supersedes" navigate={run_path(@socket, %{@run | id: supersedes})} class="text-xs text-blue-600 dark:text-blue-400 hover:underline">took over from run #<%= supersedes %></.link>
      <% end %>
      <%= unless @from_subagent? do %>
        <.link id="run-subagent" navigate={"/subagents/#{@run.subagent_id}"} class="text-xs text-blue-600 dark:text-blue-400 hover:underline">subagent <%= subagent_label(@subagent) %></.link>
      <% end %>
      <%= if @run.status in ["running", "waiting", "pending"] do %>
        <button phx-click="cancel" class="text-xs text-red-600 dark:text-red-400 hover:text-red-700 dark:hover:text-red-300 border border-red-300 dark:border-red-900 px-2 py-1 rounded">
          cancel
        </button>
      <% end %>
    </div>

    <%!-- Input message --%>
    <%= if @run.input["user_message"] do %>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-6">
        <div class="text-xs text-gray-500 mb-1">Input</div>
        <div class="text-sm text-gray-700 dark:text-gray-300"><%= @run.input["user_message"] %></div>
      </div>
    <% end %>

    <%!-- Run info --%>
    <div class="grid grid-cols-2 sm:grid-cols-3 lg:grid-cols-6 gap-2 sm:gap-4 mb-6 [&>div]:min-w-0 [&>div]:[overflow-wrap:anywhere]">
      <div id="run-caller" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="text-xs text-gray-500">Acting for</div>
        <% principal = Caller.principal(@run.caller) %>
        <%= if principal == %{} do %>
          <div class="text-sm text-gray-500">not recorded</div>
        <% else %>
          <div class="text-sm"><%= principal["name"] || Caller.label(principal) %></div>
          <div class="text-xs text-gray-500"><%= principal["kind"] %><%= if principal["name"] do %> · <%= principal["id"] %><% end %></div>
          <%= if @run.caller["kind"] in ["agent", "trigger"] and @run.caller["for"] do %>
            <div class="text-xs text-gray-500">through <%= caller_agent_label(@run.caller, @subagent_names) %></div>
          <% end %>
        <% end %>
        <div class="text-xs text-gray-500">
          <%= caller_via(@run) %><%= if principal["shared"] do %> · <span class="text-amber-700 dark:text-amber-400">shared channel</span><% end %><%= if @run.gard_id do %> · gard #<%= @run.gard_id %><% end %>
          <%= if by = (@run.origin || %{})["scheduled_by_run_id"] do %>
            · <.link id="scheduled-by" navigate={"/runs/#{by}"} class="text-blue-600 dark:text-blue-400 hover:underline">set by run #<%= by %></.link>
          <% end %>
        </div>
      </div>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="text-xs text-gray-500">Started</div>
        <div class="text-sm"><.local_time id="run-started-at" at={@run.inserted_at} /></div>
      </div>
      <div id="run-model" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="text-xs text-gray-500"><%= if length(@models) > 1, do: "Models", else: "Model" %></div>
        <%= if @models == [] do %>
          <div class="text-sm text-gray-500">none yet</div>
        <% else %>
          <div :for={model <- @models} class="text-sm"><%= model %></div>
        <% end %>
      </div>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="text-xs text-gray-500">Events</div>
        <div class="text-sm"><%= length(@events) %></div>
      </div>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="text-xs text-gray-500">Tokens</div>
        <div class="text-sm"><%= format_count(@run.input_tokens) %> in</div>
        <div class="text-xs text-gray-500"><%= format_count(@run.output_tokens) %> out</div>
      </div>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="text-xs text-gray-500">Cost</div>
        <div class="text-sm"><%= format_cost(event_cost(@events)) %></div>
        <%= if Enum.any?(@events, &(&1.event_type == "subagent_launched")) do %>
          <div class="text-xs text-gray-500"><%= format_cost(@total_cost) %> with sub-agents</div>
        <% end %>
      </div>
    </div>

    <%!-- The request this run is part of --%>
    <%= if length(@story.entries) > 1 do %>
      <div id="run-story" class="mb-6">
        <div class="flex items-baseline gap-2 mb-2">
          <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400">Request</h2>
          <span class="text-xs text-gray-500">
            <%= length(@story.entries) %> runs across <%= @story.entries |> Enum.map(& &1.run.subagent_id) |> Enum.uniq() |> length() %> subagents<%= if @story.truncated?, do: " (first #{length(@story.entries)} shown)" %>
          </span>
        </div>
        <ol class="border-l border-gray-200 dark:border-gray-800 ml-1">
          <%= for {entry, i} <- Enum.with_index(@story.entries) do %>
            <% r = entry.run %>
            <% prev = i > 0 && Enum.at(@story.entries, i - 1).run %>
            <%= if gap = prev && gap_label(prev, r) do %>
              <li class="pl-4 py-1 text-[11px] text-gray-400 dark:text-gray-600"><%= gap %></li>
            <% end %>
            <li data-story-run={r.id} class="relative pl-4">
              <span class={["absolute -left-[5px] top-3 w-2.5 h-2.5 rounded-full ring-2 ring-white dark:ring-gray-950", run_status_color(r.status)]}></span>
              <.link navigate={story_path(@from_subagent?, r)}
                style={"margin-left: #{min(entry.depth, 6) * 20}px"}
                class={[
                  "flex flex-wrap sm:flex-nowrap items-center gap-x-3 gap-y-0.5 rounded px-3 py-2 border",
                  r.id == @run.id && "bg-blue-50 dark:bg-blue-950/40 border-blue-300 dark:border-blue-800",
                  r.id != @run.id && "bg-gray-50 dark:bg-gray-900 border-gray-200 dark:border-gray-800 hover:border-gray-300 dark:hover:border-gray-700"
                ]}>
                <%= if entry.depth > 0 do %><span class="text-gray-400 dark:text-gray-600 text-xs">&#8627;</span><% end %>
                <span class="text-sm text-gray-900 dark:text-white shrink-0"><%= subagent_label(r.subagent) %></span>
                <span class="text-xs text-gray-500 shrink-0">#<%= r.id %> · <%= r.status %></span>
                <span class="text-xs text-blue-700 dark:text-blue-400 border border-blue-200 dark:border-blue-900 rounded px-1.5 shrink-0"><%= origin_label(r) %></span>
                <span class="hidden sm:block text-xs text-gray-500 truncate"><%= input_preview(r) %></span>
                <span class="w-full sm:w-auto sm:ml-auto text-xs text-gray-400 dark:text-gray-600 shrink-0"><.local_time id={"story-#{r.id}-at"} at={r.inserted_at} /></span>
              </.link>
            </li>
          <% end %>
        </ol>
      </div>
    <% end %>

    <%!-- Output --%>
    <%= if @run.output do %>
      <div class="mb-6">
        <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Output</h2>
        <.markdown text={@run.output} class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 text-sm text-gray-700 dark:text-gray-300" />
      </div>
    <% end %>

    <%!-- How it turned out, recorded after the fact --%>
    <div id="run-outcomes" class="mb-6">
      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Outcome</h2>
      <%= if @outcomes != [] do %>
        <div class="space-y-1 mb-2">
          <div :for={event <- Enum.reverse(@outcomes)} id={"outcome-#{event.sequence}"}
            class="flex flex-wrap items-baseline gap-x-3 gap-y-1 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2 [overflow-wrap:anywhere]">
            <span class={["text-xs font-medium border rounded px-1.5 shrink-0", outcome_color(event.payload)]}><%= event.payload["label"] %></span>
            <%= if score = event.payload["score"] do %>
              <span class="text-xs text-gray-600 dark:text-gray-400 shrink-0">score <%= score %></span>
            <% end %>
            <%= if text = event.payload["text"] do %>
              <span class="text-sm text-gray-700 dark:text-gray-300 min-w-0"><%= text %></span>
            <% end %>
            <span class="text-xs text-gray-500 sm:ml-auto sm:shrink-0"><%= outcome_by(event.payload["by"]) %> · <.local_time id={"outcome-#{event.sequence}-at"} at={event.inserted_at} /></span>
          </div>
        </div>
      <% end %>
      <form id="outcome-form" phx-submit="record_outcome" class="flex flex-wrap items-center gap-2">
        <input type="text" name="label" list="outcome-labels" required maxlength="64" placeholder="label: good, bad…"
          class="w-40 bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white focus:outline-none focus:border-gray-500" />
        <datalist id="outcome-labels"><option value="good" /><option value="bad" /></datalist>
        <input type="text" name="score" inputmode="decimal" placeholder="score"
          class="w-16 bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white focus:outline-none focus:border-gray-500" />
        <input type="text" name="text" placeholder="note (optional)"
          class="min-w-0 flex-1 bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white focus:outline-none focus:border-gray-500" />
        <button type="submit" class="text-xs text-gray-700 dark:text-gray-300 border border-gray-300 dark:border-gray-700 hover:border-gray-500 px-2 py-1 rounded">
          record
        </button>
      </form>
    </div>

    <%= if @run.status == "failed" do %>
      <% inspector = Runs.failure_inspector(@run) %>
      <div class="mb-6">
        <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Failure Inspector</h2>
        <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 text-sm text-gray-700 dark:text-gray-300 space-y-2">
          <div>Error class: <span class="text-gray-900 dark:text-white"><%= inspector["error_class"] || "unknown" %></span></div>
          <div>Error code: <span class="text-gray-900 dark:text-white"><%= inspector["error_code"] || "unknown" %></span></div>
          <div>Retry decision: <span class="text-gray-900 dark:text-white"><%= inspector["retry_decision"] || "unknown" %></span></div>
          <%= if checkpoint = inspector["last_checkpoint"] do %>
            <div>Last checkpoint: <span class="text-gray-900 dark:text-white">#<%= checkpoint["sequence"] %> <%= checkpoint["event_type"] %></span></div>
          <% end %>
          <%= if event = inspector["last_event"] do %>
            <div>Last event: <span class="text-gray-900 dark:text-white">#<%= event["sequence"] %> <%= event["event_type"] %></span></div>
          <% end %>
          <%= if @run.input["user_message"] do %>
            <div class="pt-2">
              <button phx-click="retry" class="text-xs text-blue-600 dark:text-blue-400 hover:text-blue-700 dark:hover:text-blue-300 border border-blue-300 dark:border-blue-900 px-3 py-1.5 rounded">
                Retry with same message
              </button>
            </div>
          <% end %>
        </div>
      </div>
    <% end %>

    <%!-- Event timeline --%>
    <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Event Log</h2>
    <div class="space-y-1">
      <%= for event <- Enum.reverse(@events) do %>
        <div id={"event-#{event.sequence}"} class={["bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2 [overflow-wrap:anywhere] scroll-mt-4 target:ring-2 target:ring-red-400 dark:target:ring-red-600", inner_call?(event) && "ml-6 sm:ml-10 border-l-2 border-l-yellow-400 dark:border-l-yellow-600"]}>
          <div class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1">
            <div class="flex items-baseline gap-x-3 min-w-0">
              <span class="text-xs text-gray-500 dark:text-gray-600 w-6 text-right shrink-0"><%= event.sequence %></span>
              <span class={["text-xs font-medium shrink-0", event_type_color(event.event_type)]}><%= event.event_type %></span>
              <span class="text-xs text-gray-500 min-w-0"><%= event_summary(event) %></span>
            </div>
            <div class="flex items-center gap-3 ml-9 sm:ml-0">
              <%= if event.event_type == "llm_response" and is_integer(event.payload["step"]) do %>
                <button phx-click="fork" phx-value-step={event.payload["step"]} title="Start a new run from the history after this step" class="whitespace-nowrap text-xs text-purple-600 dark:text-purple-400 hover:text-purple-800 dark:hover:text-purple-300 border border-purple-300 dark:border-purple-900 px-2 py-0.5 rounded">
                  fork from step <%= event.payload["step"] %>
                </button>
              <% end %>
              <.local_time id={"event-#{event.id}-at"} at={event.inserted_at} format="time" class="text-xs text-gray-400 dark:text-gray-700" />
            </div>
          </div>
          <%= if detail = event_detail(event) do %>
            <%= if String.length(detail) > 200 do %>
              <% {header, body} = split_header(detail) %>
              <details class="mt-1 ml-9 group">
                <summary class="text-xs text-gray-500 dark:text-gray-600 cursor-pointer hover:text-gray-700 dark:hover:text-gray-400">
                  <span class="whitespace-pre-wrap"><%= header %></span><span class="group-open:hidden whitespace-pre-wrap"><%= if header != "", do: "\n" %><%= truncate_preview(body, 200) %><span class="text-gray-400 dark:text-gray-700">...</span></span>
                </summary>
                <%= if prose_event?(event.event_type) do %>
                  <.markdown text={body} class="text-xs text-gray-500 dark:text-gray-600 mt-1" />
                <% else %>
                  <div class="text-xs text-gray-500 dark:text-gray-600 whitespace-pre-wrap mt-1"><%= body %></div>
                <% end %>
              </details>
            <% else %>
              <%= if prose_event?(event.event_type) do %>
                <.markdown text={detail} class="mt-1 ml-9 text-xs text-gray-500 dark:text-gray-600" />
              <% else %>
                <div class="mt-1 ml-9 text-xs text-gray-500 dark:text-gray-600 whitespace-pre-wrap"><%= detail %></div>
              <% end %>
            <% end %>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  @impl true
  def handle_event("cancel", _params, socket) do
    run = socket.assigns.run

    case Norns.Runs.Cancel.cancel(run) do
      {:ok, updated_run} ->
        {:noreply,
         socket
         |> assign_run(updated_run, Norns.Runs.list_events(run.id))
         |> put_flash(:info, "Run cancelled")}

      {:error, :finished} ->
        {:noreply, put_flash(socket, :error, "Run has already finished")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not cancel: #{inspect(reason)}")}
    end
  end

  def handle_event("fork", %{"step" => step}, socket) do
    case Norns.Runs.Fork.fork(socket.assigns.run, step: step) do
      {:ok, %{run: forked}} ->
        {:noreply, socket |> put_flash(:info, "Forked at step #{step} into run ##{forked.id}") |> push_navigate(to: run_path(socket, forked))}

      {:error, {:invalid, message}} ->
        {:noreply, put_flash(socket, :error, message)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Fork failed: #{inspect(reason)}")}
    end
  end

  def handle_event("record_outcome", params, socket) do
    attrs = params |> Map.take(["label", "score", "text"]) |> Map.put("by", %{"kind" => "dashboard"})

    case Norns.Runs.Outcomes.record(socket.assigns.run, attrs) do
      {:ok, _event} ->
        run = Runs.get_run!(socket.assigns.run.id)
        {:noreply, socket |> assign_run(run, Runs.list_events(run.id)) |> put_flash(:info, "Outcome recorded")}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, "Could not record: #{message}")}
    end
  end

  def handle_event("retry", _params, socket) do
    run = socket.assigns.run
    account = socket.assigns.account
    message = run.input["user_message"]

    if message do
      case Norns.Subagents.Registry.send_message(account.id, run.subagent_id, message, origin: %{"kind" => "retry", "run_id" => run.id}) do
        {:ok, _run_id} ->
          {:noreply, socket |> put_flash(:info, "Retrying: #{String.slice(message, 0, 60)}")}

        {:error, :agent_paused} ->
          {:noreply, socket |> put_flash(:error, "Its Agent is paused. Resume it on the Agent page.")}

        {:error, _reason} ->
          {:noreply, socket |> put_flash(:error, "Failed to retry")}
      end
    else
      {:noreply, socket |> put_flash(:error, "No message to retry")}
    end
  end

  @impl true
  def handle_info({event, _payload}, socket)
      when event in [:llm_response, :tool_call, :tool_result, :completed, :error, :waiting, :agent_resumed] do
    run = Runs.get_run!(socket.assigns.run.id)
    events = Runs.list_events(run.id)
    {:noreply, assign_run(socket, run, events)}
  end

  # An outcome lands on a run that may have ended long ago.
  def handle_info({:run_activity, %{event: :outcome, run_id: id}}, %{assigns: %{run: %{id: id}}} = socket) do
    {:noreply, assign_run(socket, socket.assigns.run, Runs.list_events(id))}
  end

  def handle_info({:run_activity, _}, %{assigns: %{story_queued: true}} = socket), do: {:noreply, socket}

  def handle_info({:run_activity, _}, socket) do
    Process.send_after(self(), :reload_story, @story_refresh_ms)
    {:noreply, assign(socket, story_queued: true)}
  end

  def handle_info(:reload_story, socket) do
    run = Runs.get_run!(socket.assigns.run.id)
    {:noreply, socket |> assign(story_queued: false) |> assign_run(run, socket.assigns.events)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Sub-subagents' calls are not on this page, so their share is a query, run
  # when the page reloads the run rather than on every render.
  defp assign_run(socket, run, events) do
    story = Story.for_run(run)

    assign(socket,
      run: run,
      events: events,
      models: Runs.models_in(events),
      outcomes: Enum.filter(events, &(&1.event_type == "outcome")),
      total_cost: Runs.cost(run, subagents: true),
      story: story,
      # The launching run is in the story, so an agent caller can be named.
      subagent_names:
        Map.new(story.entries, &{to_string(&1.run.subagent_id), subagent_label(&1.run.subagent)})
    )
  end

  # Within the page's context: under the subagent when opened from one.
  defp story_path(true, run), do: "/subagents/#{run.subagent_id}/runs/#{run.id}"
  defp story_path(_from_subagent?, run), do: "/runs/#{run.id}"

  # How the request reached the run: the trigger type, and for a channel the
  # connection and channel.
  defp caller_via(run) do
    principal = Caller.principal(run.caller)

    case principal do
      %{"via" => "channel"} ->
        Enum.join(Enum.reject([principal["connection"], principal["channel"]], &is_nil/1), " · ")

      _ ->
        run.trigger_type
    end
  end

  defp caller_agent_label(%{"id" => "subagent:" <> id} = caller, names) do
    name = Map.get(names, id) || "subagent ##{id}"
    name = if caller["agent"], do: "#{caller["agent"]} / #{name}", else: name
    if caller["run_id"], do: "#{name} (run ##{caller["run_id"]})", else: name
  end

  defp caller_agent_label(caller, _names), do: Caller.label(caller)

  # What started the run: a front door for the first run of a request, the
  # run before it for the rest.
  defp origin_label(run) do
    origin = run.origin || %{}

    case origin["kind"] do
      "launch" -> "launched"
      "ask" -> "asked by #{origin["agent"]}"
      "run" -> "started by a tool"
      "api" -> if origin["source"], do: "via #{origin["source"]}", else: "API"
      "schedule" -> if origin["self_scheduled"], do: "follow-up", else: "schedule"
      "event" -> "event"
      "webhook" -> "webhook"
      "retry" -> "retry"
      "fork" -> "fork"
      "dashboard" -> "dashboard"
      _ -> legacy_origin(run)
    end
  end

  defp legacy_origin(%{parent_run_id: id}) when not is_nil(id), do: "launched"
  defp legacy_origin(%{trigger_type: type}) when is_binary(type), do: type
  defp legacy_origin(_run), do: "run"

  defp input_preview(%{input: %{"user_message" => m}}) when m not in [nil, ""], do: m |> Content.to_text() |> String.slice(0, 120)
  defp input_preview(_run), do: ""

  # A visible break where the request sat idle: a reminder three days later.
  defp gap_label(prev, run) do
    seconds = DateTime.diff(to_dt(run.inserted_at), to_dt(prev.inserted_at))

    cond do
      seconds >= 86_400 -> "#{div(seconds, 86_400)} #{plural(div(seconds, 86_400), "day")} later"
      seconds >= 3_600 -> "#{div(seconds, 3_600)} #{plural(div(seconds, 3_600), "hour")} later"
      true -> nil
    end
  end

  defp plural(1, word), do: word
  defp plural(_, word), do: word <> "s"

  defp to_dt(%DateTime{} = dt), do: dt
  defp to_dt(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp outcome_color(payload) do
    case Norns.Runs.Outcomes.tone(payload) do
      :good -> "text-green-700 dark:text-green-400 border-green-300 dark:border-green-900"
      :bad -> "text-red-700 dark:text-red-400 border-red-300 dark:border-red-900"
      :neutral -> "text-gray-700 dark:text-gray-300 border-gray-300 dark:border-gray-700"
    end
  end


  defp outcome_by(%{"kind" => "connection"} = by) do
    who = get_in(by, ["sender", "name"]) || get_in(by, ["sender", "id"])
    where = by["connection"] || "a connection"
    if who, do: "#{who} via #{where}", else: "via #{where}"
  end

  defp outcome_by(%{"kind" => "dashboard"}), do: "dashboard"
  defp outcome_by(%{"kind" => "api", "key" => key}) when is_binary(key), do: "API (#{key})"
  defp outcome_by(_), do: "API"

  # Back to /runs with the filters it was opened from, if any.
  defp runs_path(params) do
    case for(k <- ["subagent_id", "status", "outcome"], params[k] not in [nil, ""], do: {k, params[k]}) do
      [] -> "/runs"
      query -> "/runs?" <> URI.encode_query(query)
    end
  end

  defp subagent_label(nil), do: "subagent"
  defp subagent_label(subagent), do: subagent.name

  # A fork belongs to the same subagent, so it keeps the page's context.
  defp run_path(%{assigns: %{from_subagent?: true}}, run), do: "/subagents/#{run.subagent_id}/runs/#{run.id}"
  defp run_path(_socket, run), do: "/runs/#{run.id}"

  defp run_status_color("completed"), do: "bg-green-400"
  defp run_status_color("running"), do: "bg-blue-400 animate-pulse-dot"
  defp run_status_color("waiting"), do: "bg-yellow-400 animate-pulse-dot"
  defp run_status_color("failed"), do: "bg-red-400"
  defp run_status_color(_), do: "bg-gray-400 dark:bg-gray-600"

  # A call a code-mode program made, shown indented under its run_code call.
  defp inner_call?(%{payload: %{"parent_tool_call_id" => _}}), do: true
  defp inner_call?(_event), do: false

  defp event_type_color("llm_request"), do: "text-blue-700 dark:text-blue-500"
  defp event_type_color("llm_response"), do: "text-blue-600 dark:text-blue-400"
  defp event_type_color("tool_call"), do: "text-yellow-600 dark:text-yellow-400"
  defp event_type_color("tool_result"), do: "text-yellow-600 dark:text-yellow-300"
  defp event_type_color("tool_duplicate"), do: "text-orange-600 dark:text-orange-300"
  defp event_type_color("checkpoint_saved"), do: "text-gray-500"
  defp event_type_color("context_compacted"), do: "text-purple-600 dark:text-purple-400"
  defp event_type_color("checkpoint"), do: "text-gray-500"
  defp event_type_color("retry"), do: "text-orange-600 dark:text-orange-400"
  defp event_type_color("run_completed"), do: "text-green-600 dark:text-green-400"
  defp event_type_color("run_failed"), do: "text-red-600 dark:text-red-400"
  defp event_type_color("run_started"), do: "text-gray-500 dark:text-gray-400"
  defp event_type_color("agent_completed"), do: "text-green-600 dark:text-green-400"
  defp event_type_color("agent_error"), do: "text-red-600 dark:text-red-400"
  defp event_type_color("waiting_for_user"), do: "text-yellow-600 dark:text-yellow-400"
  defp event_type_color("user_response"), do: "text-gray-900 dark:text-white"
  defp event_type_color("agent_started"), do: "text-gray-500 dark:text-gray-400"
  defp event_type_color("outcome"), do: "text-teal-600 dark:text-teal-400"
  defp event_type_color("credential_used"), do: "text-indigo-600 dark:text-indigo-400"
  defp event_type_color(_), do: "text-gray-500"

  defp event_summary(%{event_type: "llm_response", payload: %{"finish_reason" => fr}}), do: fr
  defp event_summary(%{event_type: "llm_response", payload: %{"stop_reason" => sr}}), do: sr
  defp event_summary(%{event_type: type, payload: %{"name" => name, "parent_tool_call_id" => _}}) when type in ["tool_call", "tool_result"],
    do: "#{name} · called by the program"

  defp event_summary(%{event_type: "tool_call", payload: %{"name" => name}}), do: name

  defp event_summary(%{
         event_type: "tool_call_denied",
         payload: %{"tool_name" => name, "reason" => reason}
       }),
       do: "#{name}: #{String.replace(reason, "_", " ")}"

  defp event_summary(%{event_type: "tool_result", payload: %{"name" => name}}), do: name
  defp event_summary(%{event_type: "tool_result", payload: %{"tool_call_id" => id}}), do: id
  defp event_summary(%{event_type: "tool_duplicate", payload: %{"tool_call_id" => id}}), do: id
  defp event_summary(%{event_type: "tool_duplicate", payload: %{"tool_use_id" => id}}), do: id
  defp event_summary(%{event_type: "checkpoint_saved", payload: %{"step" => s}}), do: "step #{s}"
  defp event_summary(%{event_type: "checkpoint", payload: %{"step" => s}}), do: "step #{s}"
  defp event_summary(%{event_type: "retry", payload: %{"attempt" => a}}), do: "attempt #{a}"
  defp event_summary(%{event_type: "run_failed", payload: %{"error" => e}}), do: e |> Content.to_text() |> String.slice(0, 120)
  defp event_summary(%{event_type: "agent_error", payload: %{"error" => e}}), do: e |> Content.to_text() |> String.slice(0, 120)
  defp event_summary(%{event_type: "waiting_for_user", payload: %{"question" => q}}), do: q |> Content.to_text() |> String.slice(0, 80)
  defp event_summary(%{event_type: "user_response", payload: %{"content" => c}}), do: c |> Content.to_text() |> String.slice(0, 80)
  defp event_summary(%{event_type: "outcome", payload: %{"label" => label} = p}),
    do: if(is_number(p["score"]), do: "#{label} (#{p["score"]})", else: label)

  defp event_summary(%{event_type: "credential_used", payload: %{"credential" => name} = p}) do
    result = if p["denied"], do: "denied: #{String.replace(p["denied"], "_", " ")}", else: p["status"]
    "#{name} → #{p["method"]} #{p["host"]}#{p["path"]} (#{result})"
  end

  defp event_summary(_), do: ""

  defp event_detail(%{event_type: "llm_request", payload: payload}) do
    header = "step #{payload["step"]}, #{payload["message_count"]} messages, model: #{payload["model"] || "?"}"

    input =
      case payload["messages"] do
        messages when is_list(messages) ->
          last_user =
            messages
            |> Enum.reverse()
            |> Enum.find(fn
              %{"role" => "user"} -> true
              %{role: "user"} -> true
              _ -> false
            end)

          case last_user do
            %{"content" => c} when is_binary(c) -> "input: #{String.slice(c, 0, 300)}"
            %{content: c} when is_binary(c) -> "input: #{String.slice(c, 0, 300)}"
            _ -> nil
          end

        _ ->
          nil
      end

    [header, input] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
  end

  defp event_detail(%{event_type: "llm_response", payload: payload}) do
    parts = []

    # Token usage
    parts =
      case payload["usage"] do
        %{"input_tokens" => i, "output_tokens" => o} = usage when is_integer(i) and is_integer(o) ->
          cache =
            [{"cache_read_tokens", "cached"}, {"cache_write_tokens", "written to cache"}]
            |> Enum.flat_map(fn {key, label} ->
              case usage[key] do
                n when is_integer(n) -> ["#{n} #{label}"]
                _ -> []
              end
            end)

          input = if cache == [], do: "#{i} in", else: "#{i} in (#{Enum.join(cache, ", ")})"
          model = if is_binary(payload["model"]), do: " · #{payload["model"]}", else: ""
          ["#{input} / #{o} out tokens#{model}" | parts]

        _ -> parts
      end

    # Text content; the <details> wrapper handles long replies
    parts =
      case payload["content"] do
        c when is_binary(c) and c != "" -> [c | parts]
        _ -> parts
      end

    # Tool calls
    parts =
      case payload["tool_calls"] do
        calls when is_list(calls) and calls != [] ->
          names = Enum.map_join(calls, ", ", &(&1["name"] || "?"))
          ["tool calls: #{names}" | parts]
        _ -> parts
      end

    Enum.reverse(parts) |> Enum.join("\n")
  end

  # A code-mode program (Norns.Tools.Code): show the program, not a map.
  defp event_detail(%{event_type: "tool_call", payload: %{"name" => "run_code", "arguments" => %{"code" => code}}}) when is_binary(code), do: code
  defp event_detail(%{event_type: "tool_call", payload: %{"arguments" => args}}) when is_map(args), do: inspect(args, pretty: true, limit: 500)
  defp event_detail(%{event_type: "tool_call", payload: %{"input" => input}}) when is_map(input), do: inspect(input, pretty: true, limit: 500)
  defp event_detail(%{event_type: "tool_result", payload: %{"content" => c}}) when is_binary(c), do: c
  defp event_detail(%{event_type: "tool_duplicate", payload: %{"resolution" => resolution, "idempotency_key" => key}}), do: "#{resolution}: #{key}"
  defp event_detail(%{event_type: "run_completed", payload: %{"output" => o}}), do: o || ""
  defp event_detail(%{event_type: "run_failed", payload: %{"error" => e}}), do: e
  defp event_detail(%{event_type: "agent_completed", payload: %{"output" => o}}), do: o || ""
  defp event_detail(%{event_type: "agent_error", payload: %{"error" => e}}), do: e
  defp event_detail(%{event_type: "waiting_for_user", payload: %{"question" => q}}), do: q
  defp event_detail(%{event_type: "user_response", payload: %{"content" => c}}), do: Content.to_text(c)
  defp event_detail(%{event_type: "outcome", payload: %{"text" => t}}) when is_binary(t), do: t
  defp event_detail(_), do: nil

  # Events whose body is prose from the model or the user, so it renders as
  # markdown. Tool arguments and results stay preformatted.
  defp prose_event?(type),
    do: type in ~w(llm_response run_completed agent_completed waiting_for_user user_response)

  # Truncate to `limit` chars, then trim back to the last word boundary so
  # the preview doesn't cut a word in half.
  defp truncate_preview(text, limit) do
    text
    |> String.slice(0, limit)
    |> String.replace(~r/\s+\S*$/, "")
  end

  # Splits off the first line (e.g. "N in / M out tokens") so it can stay
  # pinned next to the disclosure arrow in both collapsed and expanded state,
  # instead of being swapped out for a "collapse" label on expand.
  defp split_header(detail) do
    case String.split(detail, "\n", parts: 2) do
      [header, body] -> {header, body}
      [only] -> {"", only}
    end
  end

  # Priced from the events already on the page, so live updates need no query.
  defp event_cost(events) do
    events
    |> Enum.filter(&(&1.event_type in ["llm_response", "context_compacted"]))
    |> Enum.map(&{&1.payload["model"], &1.payload["usage"] || %{}})
    |> Norns.Runs.Cost.of_usages()
  end

  # Input and output price roughly 5x apart, so their sum converts to no
  # cost and answers no question. They are also not the context size: input
  # is re-sent and re-counted every step, so most of a big total is the same
  # prefix over again.
  defp format_count(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp format_count(_), do: "0"

  defp format_cost(%{usd: usd, unpriced: []}), do: "$" <> Decimal.to_string(Decimal.round(usd, 4), :normal)

  defp format_cost(%{usd: usd, unpriced: unpriced}) do
    models = Enum.map_join(unpriced, ", ", &(&1.model || "unknown model"))
    "$#{Decimal.to_string(Decimal.round(usd, 4), :normal)} + unpriced (#{models})"
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
