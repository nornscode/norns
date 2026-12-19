defmodule NornsWeb.CostsLive do
  @moduledoc """
  What the account costs: spend per Agent and a daily trend at `/costs`, one
  Agent's subagents (with sub-agent rollup) at `/costs?agent_id=…`, and one
  subagent's breakdown at `/costs/:subagent_id`.

  The window and Agent live in the query string (`?days=30&agent_id=…`).
  Dollars come from `Norns.Costs`, priced from the tables in
  `Norns.Runs.Cost`.
  """

  use NornsWeb, :live_view

  alias Norns.Costs

  @windows [7, 30, 90]

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Costs")

    case load_account(session) do
      {:ok, account} ->
        {:ok,
         assign(socket,
           account: account,
           current_account: account,
           agents: Norns.Agents.list_all_agents(account.id),
           windows: @windows,
           days: 30,
           agent_id: nil,
           subagent_id: nil,
           report: nil
         )}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil)}
    end
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{account: nil}} = socket), do: {:noreply, socket}

  def handle_params(params, _uri, socket) do
    days = parse_days(params["days"])
    agent_id = parse_agent(params["agent_id"], socket.assigns.agents)
    subagent_id = parse_id(params["subagent_id"])
    opts = [days: days, agent_id: agent_id]
    account_id = socket.assigns.account.id

    report =
      if subagent_id,
        do: Costs.subagent_detail(account_id, subagent_id, opts),
        else: Costs.overview(account_id, opts)

    # The subagent page names its Agent in the breadcrumb even when the link
    # into it carried no agent_id.
    crumb_agent_id = if subagent_id, do: report.agent_id, else: agent_id
    agent = Enum.find(socket.assigns.agents, &(&1.id == crumb_agent_id))

    title =
      cond do
        subagent_id -> "Costs · #{report.name || "subagent #{subagent_id}"}"
        agent -> "Costs · #{agent.name}"
        true -> "Costs"
      end

    {:noreply,
     assign(socket,
       days: days,
       agent_id: agent_id,
       agent: agent,
       subagent_id: subagent_id,
       report: report,
       page_title: title
     )}
  end

  @impl true
  def handle_event("filter", params, socket) do
    query =
      %{"days" => params["days"], "agent_id" => params["agent_id"]}
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    {:noreply, push_patch(socket, to: costs_path(socket.assigns.subagent_id, query))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @account == nil do %>
      <div class="mt-20 text-center text-gray-500">
        <p>Not authenticated. Sign in to view costs.</p>
      </div>
    <% else %>
      <.crumbs :if={@subagent_id || @agent}>
        <:crumb patch={costs_path(nil, filters(@days, nil))}>costs</:crumb>
        <:crumb :if={@agent && @subagent_id} patch={costs_path(nil, filters(@days, @agent.id))}><%= @agent.name %></:crumb>
        <:crumb :if={@agent && !@subagent_id}><%= @agent.name %></:crumb>
        <:crumb :if={@subagent_id}><%= @report.name || "subagent #{@subagent_id}" %></:crumb>
      </.crumbs>
      <div class="flex flex-wrap items-center justify-between gap-3 mb-6">
        <h1 class={["page-title", (@subagent_id || @agent) && "font-mono"]}>
          <%= cond do %>
            <% @subagent_id -> %><%= @report.name || "subagent #{@subagent_id}" %>
            <% @agent -> %><%= @agent.name %>
            <% true -> %>Costs
          <% end %>
        </h1>
        <form id="costs-filter" phx-change="filter" class="flex items-center gap-2 text-sm">
          <select name="days" class="bg-white dark:bg-gray-900 border border-gray-300 dark:border-gray-700 rounded px-2 py-1">
            <option :for={d <- @windows} value={d} selected={d == @days}>last <%= d %> days</option>
          </select>
          <input :if={@agent_id} type="hidden" name="agent_id" value={@agent_id} />
        </form>
      </div>

      <%= if @subagent_id do %>
        <.subagent_detail report={@report} days={@days} agent_id={@agent_id} />
      <% else %>
        <.overview report={@report} days={@days} agent_id={@agent_id} />
      <% end %>

      <p class="mt-8 text-xs text-gray-500">
        Priced at list rates from the table in <code>Norns.Runs.Cost</code> (override with <code>config :norns, Norns.Runs.Cost, prices: …</code>). Days are UTC. * includes calls whose model has no price; their tokens are not counted in the dollars.
      </p>
    <% end %>
    """
  end

  defp overview(assigns) do
    ~H"""
    <div class="grid grid-cols-2 sm:grid-cols-4 gap-2 sm:gap-4 mb-6">
      <.tile label="Total" value={usd(@report.total)} />
      <.tile label="LLM calls" value={count(@report.tokens.calls)} />
      <.tile label="Input / output tokens" value={"#{count(@report.tokens.input)} / #{count(@report.tokens.output)}"} />
      <.tile label="Cache hit rate" value={pct(@report.tokens.cache_read, @report.tokens.input)} />
    </div>

    <h2 class="section-title">Daily spend</h2>
    <.bars id="costs-trend" days={Enum.map(@report.days, fn {d, c} -> {d, [{c, "spend"}]} end)} />

    <%= if @agent_id do %>
      <.subagent_table report={@report} days={@days} agent_id={@agent_id} />
    <% else %>
      <.agent_table report={@report} days={@days} />
    <% end %>
    """
  end

  defp agent_table(assigns) do
    ~H"""
    <h2 class="section-title mt-8">By agent</h2>
    <%= if @report.agents == [] do %>
      <p class="text-xs text-gray-500">No LLM calls in this window.</p>
    <% else %>
      <div class="overflow-x-auto">
      <table class="w-full text-sm whitespace-nowrap [&_th+th]:pl-4 [&_td+td]:pl-4">
        <thead class="text-xs text-gray-500 text-left">
          <tr>
            <th class="py-1 font-normal">Agent</th>
            <th class="py-1 font-normal text-right">Spend</th>
            <th class="py-1 font-normal text-right">Subagents</th>
            <th class="py-1 font-normal text-right">Calls</th>
            <th class="py-1 font-normal text-right">Input</th>
            <th class="py-1 font-normal text-right">Output</th>
            <th class="py-1 font-normal text-right">Cache hit</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={a <- @report.agents} id={"agent-cost-#{a.agent_id}"} class="border-t border-gray-200 dark:border-gray-800">
            <td class="py-1.5">
              <.link :if={a.agent_id} patch={costs_path(nil, filters(@days, a.agent_id))} class="text-blue-600 dark:text-blue-400 hover:underline"><%= a.name %></.link>
              <span :if={!a.agent_id} class="text-gray-500"><%= a.name %></span>
            </td>
            <td class="py-1.5 text-right tabular-nums font-medium"><%= usd(a.cost) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= a.subagents %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(a.tokens.calls) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(a.tokens.input) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(a.tokens.output) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= pct(a.tokens.cache_read, a.tokens.input) %></td>
          </tr>
        </tbody>
      </table>
      </div>
    <% end %>
    """
  end

  defp subagent_table(assigns) do
    ~H"""
    <h2 class="section-title mt-8">By subagent</h2>
    <%= if @report.subagents == [] do %>
      <p class="text-xs text-gray-500">No LLM calls in this window.</p>
    <% else %>
      <div class="overflow-x-auto">
      <table class="w-full text-sm whitespace-nowrap [&_th+th]:pl-4 [&_td+td]:pl-4">
        <thead class="text-xs text-gray-500 text-left">
          <tr>
            <th class="py-1 font-normal">Subagent</th>
            <th class="py-1 font-normal text-right">Own</th>
            <th class="py-1 font-normal text-right">With sub-agents</th>
            <th class="py-1 font-normal text-right">Calls</th>
            <th class="py-1 font-normal text-right">Input</th>
            <th class="py-1 font-normal text-right">Output</th>
            <th class="py-1 font-normal text-right">Cache hit</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={a <- @report.subagents} id={"subagent-cost-#{a.subagent_id}"} class="border-t border-gray-200 dark:border-gray-800">
            <td class="py-1.5"><.link patch={costs_path(a.subagent_id, filters(@days, @agent_id))} class="text-blue-600 dark:text-blue-400 hover:underline"><%= a.name %></.link></td>
            <td class="py-1.5 text-right tabular-nums"><%= usd(a.own) %></td>
            <td class="py-1.5 text-right tabular-nums font-medium"><%= usd(a.rollup) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(a.tokens.calls) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(a.tokens.input) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(a.tokens.output) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= pct(a.tokens.cache_read, a.tokens.input) %></td>
          </tr>
        </tbody>
      </table>
      </div>
    <% end %>
    """
  end

  defp subagent_detail(assigns) do
    ~H"""
    <div class="grid grid-cols-2 sm:grid-cols-4 gap-2 sm:gap-4 mb-6">
      <.tile label="Own" value={usd(@report.own)} />
      <.tile label="With sub-agents" value={usd(@report.rollup)} />
      <.tile label="Input / output tokens" value={"#{count(@report.tokens.input)} / #{count(@report.tokens.output)}"} />
      <.tile label="Cache hit rate" value={pct(@report.tokens.cache_read, @report.tokens.input)} />
    </div>

    <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-1 mb-2">
      <h2 class="section-title !mb-0">Daily spend</h2>
      <div class="flex gap-4 text-xs text-gray-500">
        <span class="flex items-center gap-1"><span class="inline-block w-2.5 h-2.5 rounded-sm bg-blue-600"></span>own</span>
        <span class="flex items-center gap-1"><span class="inline-block w-2.5 h-2.5 rounded-sm bg-amber-500"></span>sub-agents</span>
      </div>
    </div>
    <.bars id="agent-trend" days={Enum.map(@report.days, fn {d, own, sub} -> {d, [{own, "own"}, {sub, "sub-agents"}]} end)} />

    <h2 class="section-title mt-8">By model (own calls)</h2>
    <%= if @report.models == [] do %>
      <p class="text-xs text-gray-500">No LLM calls of its own in this window.</p>
    <% else %>
      <div class="overflow-x-auto">
      <table class="w-full text-sm whitespace-nowrap [&_th+th]:pl-4 [&_td+td]:pl-4">
        <thead class="text-xs text-gray-500 text-left">
          <tr>
            <th class="py-1 font-normal">Model</th>
            <th class="py-1 font-normal text-right">Cost</th>
            <th class="py-1 font-normal text-right">Calls</th>
            <th class="py-1 font-normal text-right" title="Input not served from or written to the cache">Uncached in</th>
            <th class="py-1 font-normal text-right">Cache read</th>
            <th class="py-1 font-normal text-right">Cache write</th>
            <th class="py-1 font-normal text-right">Output</th>
            <th class="py-1 font-normal text-right" title="Input tokens per call: the prompt the model saw">Avg context</th>
            <th class="py-1 font-normal text-right">Max context</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={m <- @report.models} class="border-t border-gray-200 dark:border-gray-800">
            <td class="py-1.5 font-mono text-xs"><%= m.model || "(unknown)" %></td>
            <td class="py-1.5 text-right tabular-nums font-medium"><%= usd(m.cost) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(m.calls) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(m.uncached) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(m.cache_read) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(m.cache_write) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(m.output) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(m.avg_context) %></td>
            <td class="py-1.5 text-right tabular-nums"><%= count(m.max_context) %></td>
          </tr>
        </tbody>
      </table>
      </div>
    <% end %>

    <div class="grid grid-cols-1 md:grid-cols-2 gap-8 mt-8">
      <div>
        <h2 class="section-title">Sub-agents it launched</h2>
        <%= if @report.subagents == [] do %>
          <p class="text-xs text-gray-500">None in this window.</p>
        <% else %>
          <table class="w-full text-sm [&_td+td]:pl-3">
            <tr :for={s <- @report.subagents} id={"subagent-cost-#{s.subagent_id}"} class="border-t border-gray-200 dark:border-gray-800">
              <td class="py-1.5"><.link patch={costs_path(s.subagent_id, filters(@days, @agent_id))} class="text-blue-600 dark:text-blue-400 hover:underline"><%= s.name %></.link></td>
              <td class="py-1.5 text-right tabular-nums text-gray-500"><%= count(s.tokens.calls) %> calls</td>
              <td class="py-1.5 text-right tabular-nums font-medium"><%= usd(s.cost) %></td>
            </tr>
          </table>
        <% end %>
      </div>
      <div>
        <h2 class="section-title">Most expensive runs (with sub-agents)</h2>
        <%= if @report.top_runs == [] do %>
          <p class="text-xs text-gray-500">None in this window.</p>
        <% else %>
          <table class="w-full text-sm [&_td+td]:pl-3">
            <tr :for={r <- @report.top_runs} id={"run-cost-#{r.run_id}"} class="border-t border-gray-200 dark:border-gray-800">
              <td class="py-1.5"><.link navigate={"/runs/#{r.run_id}"} class="text-blue-600 dark:text-blue-400 hover:underline">run <%= r.run_id %></.link></td>
              <td class="py-1.5 text-right tabular-nums text-gray-500"><%= count(r.tokens.calls) %> calls, max context <%= count(r.tokens.max_input) %></td>
              <td class="py-1.5 text-right tabular-nums font-medium"><%= usd(r.cost) %></td>
            </tr>
          </table>
        <% end %>
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true

  defp tile(assigns) do
    ~H"""
    <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
      <div class="stat-label"><%= @label %></div>
      <div class="stat-value !text-lg font-semibold"><%= @value %></div>
    </div>
    """
  end

  # A bar per day; each bar stacks its segments bottom-up. Hovering a bar
  # shows the day and each segment's dollars.
  attr :id, :string, required: true
  attr :days, :list, required: true

  defp bars(assigns) do
    max =
      assigns.days
      |> Enum.map(fn {_d, segs} -> segs |> Enum.map(fn {c, _} -> to_f(c) end) |> Enum.sum() end)
      |> Enum.max(fn -> 0.0 end)

    assigns = assign(assigns, max: max, last: length(assigns.days) - 1)

    ~H"""
    <div id={@id} class="border-b border-gray-300 dark:border-gray-700">
      <div class="flex items-end gap-[2px] h-32">
        <div
          :for={{{day, segs}, i} <- Enum.with_index(@days)}
          class="flex-1 h-full flex flex-col-reverse gap-[2px] hover:bg-gray-100 dark:hover:bg-gray-900"
          title={"#{day}\n" <> Enum.map_join(segs, "\n", fn {c, label} -> "#{label}: #{usd(c)}" end)}
        >
          <div
            :for={{{c, label}, j} <- Enum.with_index(segs)}
            :if={to_f(c) > 0}
            class={["w-full", j == 0 && "bg-blue-600", j == 1 && "bg-amber-500", top_segment?(segs, j) && "rounded-t"]}
            style={"height: #{height(c, @max)}%"}
            data-segment={label}
            data-day={i}
          >
          </div>
        </div>
      </div>
    </div>
    <div class="flex justify-between text-xs text-gray-500 mt-1">
      <span><%= @days |> List.first() |> elem(0) %></span>
      <span>peak <%= :erlang.float_to_binary(@max, decimals: 2) |> then(&"$#{&1}/day") %></span>
      <span><%= @days |> List.last() |> elem(0) %></span>
    </div>
    """
  end

  defp top_segment?(segs, j) do
    last_nonzero = segs |> Enum.with_index() |> Enum.filter(fn {{c, _}, _} -> to_f(c) > 0 end) |> List.last()
    match?({_, ^j}, last_nonzero)
  end

  defp height(_c, max) when max <= 0, do: 0
  defp height(c, max), do: Float.round(to_f(c) / max * 100, 2)

  defp to_f(%{usd: usd}), do: Decimal.to_float(usd)

  defp usd(%{usd: usd, unpriced: unpriced}) do
    d = Decimal.to_float(usd)
    s = if d > 0 and d < 0.01, do: "<$0.01", else: "$" <> :erlang.float_to_binary(d, decimals: 2)
    if unpriced == [], do: s, else: s <> "*"
  end

  defp count(n) when is_integer(n) and n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)}M"
  defp count(n) when is_integer(n) and n >= 10_000, do: "#{Float.round(n / 1_000, 1)}K"
  defp count(n) when is_integer(n), do: Integer.to_string(n)
  defp count(_), do: "0"

  defp pct(_part, 0), do: "–"
  defp pct(part, whole), do: "#{round(part / whole * 100)}%"

  defp filters(days, agent_id) do
    [{"days", days}, {"agent_id", agent_id}] |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp costs_path(nil, []), do: "/costs"
  defp costs_path(nil, query), do: "/costs?" <> URI.encode_query(query)
  defp costs_path(subagent_id, []), do: "/costs/#{subagent_id}"
  defp costs_path(subagent_id, query), do: "/costs/#{subagent_id}?" <> URI.encode_query(query)

  defp parse_days(value) do
    case Integer.parse(to_string(value)) do
      {d, ""} when d in @windows -> d
      _ -> 30
    end
  end

  defp parse_agent(value, agents) do
    with id when is_integer(id) <- parse_id(value),
         true <- Enum.any?(agents, &(&1.id == id)) do
      id
    else
      _ -> nil
    end
  end

  defp parse_id(nil), do: nil

  defp parse_id(value) do
    case Integer.parse(to_string(value)) do
      {id, ""} -> id
      _ -> nil
    end
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
