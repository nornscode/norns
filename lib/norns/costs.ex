defmodule Norns.Costs do
  @moduledoc """
  What an account's subagents cost over a window of days, for the costs page.

  Reads the token counts on `llm_response` and `context_compacted` events,
  summed in the database per run, model and UTC day, and prices them with
  `Norns.Runs.Cost` (prices live in code and config, never in the log).

  Each subagent gets two numbers:

    * `own` — the calls made in that subagent's own runs.
    * `rollup` — `own` plus every call in a sub-agent run it launched
      (through `parent_run_id`, any depth). A subagent that appears more than
      once up a chain is credited once.

  Summing `own` over subagents gives the account total; summing `rollup` does not.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Subagents.Subagent
  alias Norns.Runs.{Cost, Run, RunEvent}

  @llm_events ["llm_response", "context_compacted"]
  @max_depth 32

  @doc """
  The account's cost overview: the total, a daily trend, one row per Agent
  (`agents`), and one row per subagent that made or rolled up any call in the
  window (`subagents`).

  Options: `:days` (default 30), `:agent_id` (only runs in that agent).
  """
  def overview(account_id, opts \\ []) do
    %{rows: rows, chains: chains, dates: dates} = load(account_id, opts)

    credited =
      Enum.reduce(rows, %{}, fn row, acc ->
        subagents = chains |> Map.get(row.run_id, [{row.run_id, row.subagent_id}]) |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        Enum.reduce(subagents, acc, fn subagent_id, acc ->
          kind = if subagent_id == row.subagent_id, do: :own, else: :sub
          acc |> Map.put_new(subagent_id, %{own: [], sub: []}) |> Map.update!(subagent_id, &Map.update!(&1, kind, fn rs -> [row | rs] end))
        end)
      end)

    names = subagent_names(account_id, Map.keys(credited))

    subagents =
      credited
      |> Enum.map(fn {subagent_id, %{own: own, sub: sub}} ->
        %{
          subagent_id: subagent_id,
          name: Map.get(names, subagent_id, "agent #{subagent_id}"),
          own: price(own),
          rollup: price(own ++ sub),
          tokens: tokens(own)
        }
      end)
      |> Enum.sort_by(&Decimal.to_float(&1.rollup.usd), :desc)

    %{
      total: price(rows),
      tokens: tokens(rows),
      days: daily(rows, dates),
      agents: by_agent(account_id, rows),
      subagents: subagents
    }
  end

  # One row per Agent: the calls made in its runs (each call counted once, so
  # the rows add up to the total) and how many of its subagents made calls.
  defp by_agent(account_id, rows) do
    names = Map.new(Norns.Agents.list_all_agents(account_id), &{&1.id, &1.name})

    rows
    |> Enum.group_by(& &1.agent_id)
    |> Enum.map(fn {agent_id, rs} ->
      %{
        agent_id: agent_id,
        name: if(agent_id, do: Map.get(names, agent_id, "agent #{agent_id}"), else: "(no agent)"),
        cost: price(rs),
        subagents: rs |> Enum.map(& &1.subagent_id) |> Enum.uniq() |> length(),
        tokens: tokens(rs)
      }
    end)
    |> Enum.sort_by(&Decimal.to_float(&1.cost.usd), :desc)
  end

  @doc """
  One subagent's costs: own and rolled-up totals, a daily trend split into own
  and sub-agent spend, a per-model token breakdown (cached vs uncached,
  input vs output, context size), the sub-agents it pays for, and its most
  expensive runs (with their sub-agents).
  """
  def subagent_detail(account_id, subagent_id, opts \\ []) do
    %{rows: rows, chains: chains, dates: dates} = load(account_id, opts)

    tagged =
      Enum.flat_map(rows, fn row ->
        case chains |> Map.get(row.run_id, [{row.run_id, row.subagent_id}]) |> top_run(subagent_id) do
          nil -> []
          top -> [Map.put(row, :top_run_id, top)]
        end
      end)

    {own, sub} = Enum.split_with(tagged, &(&1.subagent_id == subagent_id))
    names = subagent_names(account_id, [subagent_id | Enum.map(sub, & &1.subagent_id)])

    %{
      subagent_id: subagent_id,
      agent_id: Repo.one(from s in Subagent, where: s.id == ^subagent_id and s.account_id == ^account_id, select: s.agent_id),
      name: Map.get(names, subagent_id),
      own: price(own),
      rollup: price(tagged),
      tokens: tokens(own),
      days: Enum.zip_with(daily(own, dates), daily(sub, dates), fn {d, o}, {d, s} -> {d, o, s} end),
      models: models(own),
      subagents:
        sub
        |> Enum.group_by(& &1.subagent_id)
        |> Enum.map(fn {id, rs} -> %{subagent_id: id, name: Map.get(names, id, "agent #{id}"), cost: price(rs), tokens: tokens(rs)} end)
        |> Enum.sort_by(&Decimal.to_float(&1.cost.usd), :desc),
      top_runs:
        tagged
        |> Enum.group_by(& &1.top_run_id)
        |> Enum.map(fn {run_id, rs} -> %{run_id: run_id, cost: price(rs), tokens: tokens(rs)} end)
        |> Enum.sort_by(&Decimal.to_float(&1.cost.usd), :desc)
        |> Enum.take(10)
    }
  end

  # -- loading ---------------------------------------------------------------

  defp load(account_id, opts) do
    days = Keyword.get(opts, :days, 30)
    today = Date.utc_today()
    first = Date.add(today, -(days - 1))
    since = DateTime.new!(first, ~T[00:00:00], "Etc/UTC")

    rows = usage_rows(account_id, since, Keyword.get(opts, :agent_id))

    %{rows: rows, chains: chains(account_id, rows), dates: Date.range(first, today)}
  end

  defp usage_rows(account_id, since, agent_id) do
    RunEvent
    |> join(:inner, [e], r in Run, on: r.id == e.run_id)
    |> where([e, r], e.account_id == ^account_id and r.account_id == ^account_id)
    |> where([e], e.event_type in @llm_events and e.inserted_at >= ^since)
    |> then(fn q -> if agent_id, do: where(q, [_e, r], r.agent_id == ^agent_id), else: q end)
    |> group_by([e, r], [r.id, r.agent_id, r.subagent_id, r.parent_run_id, fragment("?->>'model'", e.payload), fragment("?::date", e.inserted_at)])
    |> select([e, r], %{
      run_id: r.id,
      agent_id: r.agent_id,
      subagent_id: r.subagent_id,
      parent_run_id: r.parent_run_id,
      model: fragment("?->>'model'", e.payload),
      day: fragment("?::date", e.inserted_at),
      calls: count(e.id),
      input: type(sum(fragment("COALESCE((?->'usage'->>'input_tokens')::bigint, 0)", e.payload)), :integer),
      output: type(sum(fragment("COALESCE((?->'usage'->>'output_tokens')::bigint, 0)", e.payload)), :integer),
      cache_read: type(sum(fragment("COALESCE((?->'usage'->>'cache_read_tokens')::bigint, 0)", e.payload)), :integer),
      cache_write: type(sum(fragment("COALESCE((?->'usage'->>'cache_write_tokens')::bigint, 0)", e.payload)), :integer),
      max_input: type(max(fragment("COALESCE((?->'usage'->>'input_tokens')::bigint, 0)", e.payload)), :integer)
    })
    |> Repo.all()
  end

  # For each run with usage, its chain of `{run_id, subagent_id}` from itself up
  # to the root run. Parents are fetched a level at a time; a parent outside
  # the window still counts.
  defp chains(account_id, rows) do
    known = Map.new(rows, &{&1.run_id, {&1.subagent_id, &1.parent_run_id}})
    known = fetch_parents(account_id, known, 0)

    known
    |> Map.keys()
    |> Map.new(fn run_id -> {run_id, walk(known, run_id, [], 0)} end)
  end

  defp fetch_parents(_account_id, known, depth) when depth >= @max_depth, do: known

  defp fetch_parents(account_id, known, depth) do
    missing =
      known
      |> Map.values()
      |> Enum.map(&elem(&1, 1))
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(known, &1)))
      |> Enum.uniq()

    if missing == [] do
      known
    else
      found =
        from(r in Run, where: r.id in ^missing and r.account_id == ^account_id, select: {r.id, {r.subagent_id, r.parent_run_id}})
        |> Repo.all()
        |> Map.new()

      # A parent in another account (never expected) ends the chain.
      found = Enum.reduce(missing, found, fn id, acc -> Map.put_new(acc, id, {nil, nil}) end)
      fetch_parents(account_id, Map.merge(known, found), depth + 1)
    end
  end

  defp walk(_known, nil, acc, _depth), do: Enum.reverse(acc)
  defp walk(_known, _run_id, acc, depth) when depth >= @max_depth, do: Enum.reverse(acc)

  defp walk(known, run_id, acc, depth) do
    case Map.get(known, run_id) do
      {nil, _} -> Enum.reverse(acc)
      {subagent_id, parent} -> walk(known, parent, [{run_id, subagent_id} | acc], depth + 1)
      nil -> Enum.reverse(acc)
    end
  end

  # The topmost run of `subagent_id` in a chain, or nil when the subagent is not in it.
  defp top_run(chain, subagent_id) do
    chain
    |> Enum.filter(fn {_run, subagent} -> subagent == subagent_id end)
    |> List.last()
    |> case do
      nil -> nil
      {run_id, _} -> run_id
    end
  end

  defp subagent_names(account_id, ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    from(a in Subagent, where: a.id in ^ids and a.account_id == ^account_id, select: {a.id, a.name})
    |> Repo.all()
    |> Map.new()
  end

  # -- summing ---------------------------------------------------------------

  defp price(rows) do
    rows
    |> Enum.map(fn r ->
      {r.model,
       %{
         "input_tokens" => r.input,
         "output_tokens" => r.output,
         "cache_read_tokens" => r.cache_read,
         "cache_write_tokens" => r.cache_write
       }}
    end)
    |> Cost.of_usages()
  end

  defp tokens(rows) do
    Enum.reduce(rows, %{calls: 0, input: 0, output: 0, cache_read: 0, cache_write: 0, max_input: 0}, fn r, acc ->
      %{
        calls: acc.calls + r.calls,
        input: acc.input + r.input,
        output: acc.output + r.output,
        cache_read: acc.cache_read + r.cache_read,
        cache_write: acc.cache_write + r.cache_write,
        max_input: max(acc.max_input, r.max_input || 0)
      }
    end)
  end

  defp daily(rows, dates) do
    by_day = Enum.group_by(rows, & &1.day)
    Enum.map(dates, fn d -> {d, price(Map.get(by_day, d, []))} end)
  end

  defp models(rows) do
    rows
    |> Enum.group_by(& &1.model)
    |> Enum.map(fn {model, rs} ->
      t = tokens(rs)

      %{
        model: model,
        cost: price(rs),
        calls: t.calls,
        input: t.input,
        uncached: max(t.input - t.cache_read - t.cache_write, 0),
        cache_read: t.cache_read,
        cache_write: t.cache_write,
        output: t.output,
        avg_context: if(t.calls > 0, do: div(t.input, t.calls), else: 0),
        max_context: t.max_input
      }
    end)
    |> Enum.sort_by(&Decimal.to_float(&1.cost.usd), :desc)
  end
end
