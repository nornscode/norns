defmodule Norns.Tools.Catalog do
  @moduledoc """
  What tools a subagent in a given account can actually call right now.

  The tool list a subagent is offered is composed from built-ins, the tools an
  subagent was handed directly, and the tools advertised by connected workers,
  deduplicated by name. That composition was previously repeated at each call
  site, which meant a page or an API could describe a tool surface that didn't
  match what subagents were really given. It lives here instead.

  Worker tools are only real while their worker is connected. A tool that
  vanishes when a container restarts is not the same kind of thing as a
  built-in, so `source` is always reported and callers should treat
  `:worker` as conditional.
  """

  alias Norns.Subagents.ToolPolicy
  alias Norns.Tools.Builtins
  alias Norns.Workers.WorkerRegistry

  @doc """
  Tools available to `account_id`, deduplicated by name.

  Precedence: built-ins first, then the subagent's own, then worker. An earlier
  entry shadows a later one with the same name, so a worker cannot displace a
  built-in.

  Options, all of which narrow the list the way dispatch narrows it:

    * `:extra` — tools handed straight to a subagent (its def's own list)
    * `:policy` — a `Norns.Subagents.ToolPolicy`; its allowlist filters
      `:extra` and worker tools, and its `builtins` list filters the
      built-ins. A withheld built-in's name stays reserved: a worker tool by
      that name is not offered in its place, since dispatch would intercept
      it as the built-in
    * `:gard` — worker tools from that gard plus the no-gard workers', the
      gard winning a name collision; each carries the gard dispatch will
      send it to (`Tool.gard`). Without it, no-gard workers' tools only. A
      list offered to a model must only name tools dispatch can reach
    * `:goal_tools` — which goal built-ins (`Builtins.goal_names/0`) to keep;
      a subagent gets them only while it has an active goal or checks one.
      Default `:all`, for the account-wide view
    * `:agent` — only worker tools of workers serving that agent (the
      subagent's). Without it, every agent's

  With no options this is the account-wide view a tools page wants. With all
  of them it is exactly what one subagent is offered on its next step — and that
  is the point: a subagent used to compose this itself, so the page could
  describe a tool surface no subagent actually had.
  """
  @spec for_account(term(), keyword()) :: [Norns.Tools.Tool.t()]
  def for_account(account_id, opts \\ []) do
    policy = Keyword.get(opts, :policy, %ToolPolicy{})
    extra = ToolPolicy.filter(policy, Keyword.get(opts, :extra, []))
    worker = ToolPolicy.filter(policy, WorkerRegistry.available_tools(account_id, Keyword.take(opts, [:gard, :agent])))

    builtins =
      policy
      |> ToolPolicy.filter(Builtins.all())
      |> then(fn tools ->
        case Keyword.get(opts, :goal_tools, :all) do
          :all -> tools
          names -> Enum.reject(tools, &(&1.name in Builtins.goal_names() and &1.name not in names))
        end
      end)
    others = Enum.reject(extra ++ worker, &Builtins.builtin?(&1.name))

    Enum.uniq_by(builtins ++ others, & &1.name)
  end

  @doc """
  Context a caller needs to interpret an empty or short tool list.

  `workers_connected: 0` means nothing is serving tools *for this account*.

  `llm_available` has wider scope on purpose: LLM dispatch falls back to
  `:default`-account workers, which serve every account, while tool dispatch does
  not. So `workers_connected: 0` alongside `llm_available: true` is coherent,
  not a contradiction — a shared LLM worker can run the subagent's reasoning while
  it has no tools of its own to call.
  """
  @spec availability(term()) :: map()
  def availability(account_id) do
    workers = WorkerRegistry.connected_workers(account_id)

    %{
      workers_connected: length(workers),
      workers: workers,
      llm_available: WorkerRegistry.llm_available?(account_id)
    }
  end

  @doc """
  The account's worker tools as the tools page shows them: one entry per
  name, including tools whose worker is away, with who serves each.

  Every worker that advertised a tool counts, live or not: connected
  workers' last join (`Norns.Tools.WorkerTools`) and serverless workers'
  declarations. Several workers serving one name are copies of one tool
  when their definitions match (calls rotate between the live ones), and
  `conflict?` when two workers that can serve the same agent advertise
  different ones (a call could land on either). Workers of different agents
  never meet in dispatch, so their differing `now` tools are not a conflict.

  Each entry: `name`, `pack`, `description`, `status` (`:live`, `:asleep`
  or `:gone`, the best of its workers), `last_seen_at`, `workers` (each
  `%{worker_id, status, last_seen_at, gard_id, agent_ids}`), `definitions`
  (one per distinct definition: `hash`, `description`, `input_schema`,
  `side_effect`, `pack`, `workers`), `conflict?`, `health` (the
  `Norns.Tools.Health` row for the last 7 days, or nil) and `offered_to`
  (names of the live subagents whose tool policy allows it).

  `:agent_id` narrows to the tools of workers serving that agent.
  """
  @spec entries(integer(), keyword()) :: [map()]
  def entries(account_id, opts \\ []) do
    agent_id = Keyword.get(opts, :agent_id)
    scope = if agent_id, do: [agent_id], else: :all
    live = account_id |> WorkerRegistry.connected_workers() |> MapSet.new(& &1.worker_id)

    declared =
      for w <- Norns.Workers.ServerlessWorkers.list_serverless_workers(account_id), w.enabled, tool <- w.tools do
        serving(w.worker_id, tool, w.agent_ids, nil, w.last_woken_at || w.updated_at,
          if(MapSet.member?(live, w.worker_id), do: :live, else: :asleep))
      end

    asleep = MapSet.new(declared, & &1.worker_id)

    seen =
      for row <- Norns.Tools.WorkerTools.list(account_id) do
        status =
          cond do
            MapSet.member?(live, row.worker_id) -> :live
            MapSet.member?(asleep, row.worker_id) -> :asleep
            true -> :gone
          end

        %{serving(row.worker_id, row, row.agent_ids, row.gard_id, row.last_seen_at, status) | hash: row.definition_hash}
      end

    health = account_id |> Norns.Tools.Health.summary(agents: scope) |> Map.new(&{&1.name, &1})
    shared = shared_agents(account_id)
    subagents = for s <- Norns.Subagents.list_subagents(account_id, scope), do: {s, policy_of(s, shared)}

    (seen ++ declared)
    |> Enum.uniq_by(&{&1.worker_id, &1.name})
    |> Enum.filter(&serves?(&1, agent_id))
    |> Enum.reject(&Builtins.builtin?(&1.name))
    |> Enum.group_by(& &1.name)
    |> Enum.map(fn {name, servings} -> entry(name, servings, health, subagents) end)
    |> Enum.sort_by(&{&1.pack || "~", &1.name})
  end

  @doc """
  What the subagents of agent `agent_id` may call, grouped by pack: the
  Agent page's tools section. Worker tools only; built-ins are not listed.

  Returns `%{packs: [...], open: [names]}`. `open` names the subagents with
  no allowlist, offered every tool this agent's workers serve. Each pack
  (`nil` for tools in none) is `%{pack, tools, subagents, missing?}`: `tools`
  are `entries/2` entries offered to at least one subagent, plus a
  `%{name, status: :missing}` stub for each name an allowlist names that no
  worker of this agent serves; `subagents` are the names offered any of it,
  or naming the pack; `missing?` when a subagent names the pack but no
  worker serves anything in it. A tool whose status is not `:live` cannot
  be called right now.
  """
  @spec allowed(integer(), integer()) :: %{packs: [map()], open: [String.t()]}
  def allowed(account_id, agent_id) do
    entries = entries(account_id, agent_id: agent_id)
    shared = shared_agents(account_id)
    policies = for s <- Norns.Subagents.list_subagents(account_id, [agent_id]), do: {s.name, policy_of(s, shared)}
    served = MapSet.new(entries, & &1.name)
    served_packs = entries |> Enum.map(& &1.pack) |> Enum.reject(&is_nil/1) |> MapSet.new()

    offered = Enum.filter(entries, &(&1.offered_to != []))

    missing =
      for {name, %ToolPolicy{mode: :allowlist} = p} <- policies,
          tool <- p.allowed_tools,
          not MapSet.member?(served, tool),
          not Builtins.builtin?(tool),
          reduce: %{} do
        acc -> Map.update(acc, tool, [name], &[name | &1])
      end
      |> Enum.map(fn {tool, names} -> %{name: tool, status: :missing, pack: nil, offered_to: Enum.sort(names)} end)

    named_packs =
      for {name, %ToolPolicy{mode: :allowlist} = p} <- policies, pack <- p.packs, reduce: %{} do
        acc -> Map.update(acc, pack, [name], &[name | &1])
      end

    by_pack = Enum.group_by(offered ++ missing, & &1.pack)
    packs = by_pack |> Map.keys() |> Enum.concat(Map.keys(named_packs)) |> Enum.uniq()

    %{
      open: for({name, %ToolPolicy{mode: :open}} <- policies, do: name) |> Enum.sort(),
      packs:
        packs
        |> Enum.map(fn pack ->
          tools = by_pack |> Map.get(pack, []) |> Enum.sort_by(&{&1.status == :missing, &1.name})
          subagents = (Enum.flat_map(tools, & &1.offered_to) ++ Map.get(named_packs, pack, [])) |> Enum.uniq() |> Enum.sort()
          %{pack: pack, tools: tools, subagents: subagents, missing?: pack != nil and not MapSet.member?(served_packs, pack)}
        end)
        |> Enum.sort_by(&{&1.pack == nil, &1.pack})
    }
  end

  @status_rank %{live: 0, asleep: 1, gone: 2}

  defp shared_agents(account_id), do: account_id |> Norns.Agents.shared_ids() |> MapSet.new()

  defp policy_of(subagent, shared),
    do: ToolPolicy.from_config(subagent.model_config, shared_workers: MapSet.member?(shared, subagent.agent_id))

  defp entry(name, servings, health, subagents) do
    servings = Enum.sort_by(servings, &{@status_rank[&1.status], &1.worker_id})
    lead = hd(servings)
    worker_keys = [:worker_id, :status, :last_seen_at, :gard_id, :agent_ids]

    definitions =
      servings
      |> Enum.group_by(& &1.hash)
      |> Enum.map(fn {hash, same} ->
        first = hd(same)

        %{
          hash: hash,
          description: first.description,
          input_schema: first.input_schema,
          side_effect: first.side_effect,
          pack: first.pack,
          workers: Enum.map(same, &Map.take(&1, worker_keys))
        }
      end)
      |> Enum.sort_by(fn d -> {@status_rank[hd(d.workers).status], -length(d.workers)} end)

    %{
      name: name,
      pack: lead.pack,
      description: lead.description,
      status: lead.status,
      last_seen_at: servings |> Enum.map(& &1.last_seen_at) |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end),
      workers: Enum.map(servings, &Map.take(&1, worker_keys)),
      definitions: definitions,
      conflict?: conflict?(servings),
      health: Map.get(health, name),
      offered_to: offered_to(subagents, servings, name, lead.pack)
    }
  end

  # Two workers with different definitions that dispatch could both pick for
  # one agent's call. NULL agent_ids serves every agent.
  defp conflict?(servings) do
    for(a <- servings, b <- servings, a.worker_id < b.worker_id, a.hash != b.hash, do: {a, b})
    |> Enum.any?(fn {a, b} -> overlap?(a.agent_ids, b.agent_ids) end)
  end

  defp overlap?(nil, _), do: true
  defp overlap?(_, nil), do: true
  defp overlap?(a, b), do: Enum.any?(a, &(&1 in b))

  defp offered_to(subagents, servings, name, pack) do
    for {s, policy} <- subagents,
        Enum.any?(servings, &serves?(&1, s.agent_id)),
        ToolPolicy.authorize(policy, name, pack) == :ok,
        do: s.name
  end

  defp serving(worker_id, tool, agent_ids, gard_id, last_seen_at, status) do
    get = fn key -> Map.get(tool, key) || Map.get(tool, to_string(key)) end

    %{
      worker_id: worker_id,
      name: get.(:name),
      pack: get.(:pack),
      description: get.(:description) || "",
      input_schema: get.(:input_schema) || %{},
      side_effect: get.(:side_effect) == true,
      agent_ids: agent_ids,
      gard_id: gard_id,
      last_seen_at: last_seen_at,
      status: status,
      hash: if(is_map(tool) and not is_struct(tool), do: Norns.Tools.WorkerTools.definition_hash(tool))
    }
  end

  defp serves?(_serving, nil), do: true
  defp serves?(%{agent_ids: nil}, _agent_id), do: true
  defp serves?(%{agent_ids: ids}, agent_id), do: agent_id in ids

  @doc "Normalize a tool's `source` into a stable string for API output."
  @spec source(Norns.Tools.Tool.t()) :: String.t()
  def source(%{source: :builtin}), do: "builtin"
  def source(%{source: {:remote, _}}), do: "worker"
  def source(_), do: "local"
end
