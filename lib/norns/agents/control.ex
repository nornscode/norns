defmodule Norns.Agents.Control do
  @moduledoc """
  Stopping and capping an Agent: pause, resume, and spend caps.

  ## Pause

  Cancelling one run is not enough to stop an agent, because it wakes again
  on its next trigger, message or schedule. Pausing an Agent stops all of it:

    * every run under way in it is cancelled (`Norns.Runs.Cancel`);
    * new runs are refused with `{:error, :agent_paused}`
      (`Norns.Subagents.Registry.send_message/4`), so API and dashboard
      messages get a clear error;
    * schedule and event triggers skip their firing;
    * a hook delivery is accepted and held (`held_messages`), and a message on
      a connection is queued as when its conversation is busy.

  Resume delivers what was held and queued, oldest first, and replays
  nothing else: a firing skipped while paused stays skipped.

  ## Spend caps

  An Agent may carry a ceiling in US dollars per UTC hour and per UTC day.
  Before each LLM call (`Norns.Subagents.Process`) the Agent's spend in the
  current window is summed from the usage on its `llm_response` and
  `context_compacted` events and priced with `Norns.Runs.Cost`, as the costs
  page does. At or over a cap, the run fails with `budget_exceeded` and the
  Agent pauses until the window ends (`paused_until`); the minutely
  scheduler resumes it then (`resume_expired/0`). Someone can resume it
  sooner, but the next call over the cap pauses it again.

  Calls to a model with no price are not counted: their tokens are reported
  as unpriced (`spend/3`), never as free, and an operator can add a price in
  config.
  """

  import Ecto.Query
  require Logger

  alias Norns.Repo
  alias Norns.Agents.Agent
  alias Norns.Runs.{Cost, Run, RunEvent}

  @active ["pending", "running", "waiting"]
  @llm_events ["llm_response", "context_compacted"]

  # -- pause -------------------------------------------------------------------

  @doc "Whether `agent` is paused right now (a spend-cap pause past its end is not)."
  def paused?(%Agent{paused_at: nil}), do: false
  def paused?(%Agent{paused_until: nil}), do: true
  def paused?(%Agent{paused_until: until}), do: DateTime.compare(until, DateTime.utc_now()) == :gt

  @doc "The paused Agent a subagent belongs to, or nil when it may run."
  def paused_agent_of(subagent_id) do
    agent =
      Repo.one(
        from a in Agent,
          join: s in Norns.Subagents.Subagent,
          on: s.agent_id == a.id,
          where: s.id == ^subagent_id and not is_nil(a.paused_at)
      )

    if agent && paused?(agent), do: agent
  end

  @doc """
  Pause `agent`: stamp it, then cancel every run under way in it. Options:
  `:reason` (`"manual"`, the default, or `"budget_exceeded"`) and `:until`
  (when it resumes on its own). Pausing a paused Agent updates the reason.
  """
  def pause(%Agent{} = agent, opts \\ []) do
    reason = Keyword.get(opts, :reason, "manual")
    until = Keyword.get(opts, :until)

    {:ok, agent} =
      agent
      |> Ecto.Changeset.change(paused_at: agent.paused_at || DateTime.utc_now(), paused_reason: reason, paused_until: until)
      |> Repo.update()

    cancel_active_runs(agent)
    broadcast(agent)
    {:ok, agent}
  end

  @doc "Resume `agent` and deliver what arrived while it was paused."
  def resume(%Agent{} = agent) do
    {:ok, agent} =
      agent
      |> Ecto.Changeset.change(paused_at: nil, paused_reason: nil, paused_until: nil)
      |> Repo.update()

    deliver_held(agent)
    flush_connections(agent)
    broadcast(agent)
    {:ok, agent}
  end

  @doc """
  Resume every Agent whose spend-cap pause has run out, and retry held
  messages of running Agents that could not be delivered at resume (their
  conversation was busy). Called by the minutely scheduler.
  """
  def resume_expired do
    now = DateTime.utc_now()

    Repo.all(from a in Agent, where: not is_nil(a.paused_at) and not is_nil(a.paused_until) and a.paused_until <= ^now)
    |> Enum.each(&resume/1)

    Repo.all(
      from a in Agent,
        join: h in "held_messages",
        on: h.agent_id == a.id,
        where: is_nil(a.paused_at),
        distinct: true
    )
    |> Enum.each(&deliver_held/1)
  end

  defp cancel_active_runs(agent) do
    from(r in Run, where: r.account_id == ^agent.account_id and r.agent_id == ^agent.id and r.status in @active)
    |> Repo.all()
    |> Enum.each(&Norns.Runs.Cancel.cancel/1)
  end

  defp broadcast(agent) do
    Phoenix.PubSub.broadcast(Norns.PubSub, Norns.Runs.agent_topic(agent.id), {:agent_control, agent.id})
  end

  # -- held messages -----------------------------------------------------------

  @held_opts ~w(conversation_key trigger_type origin)a

  @doc "Keep a message for a paused Agent's subagent, to start its run on resume."
  def hold(%Agent{} = agent, subagent_id, content, opts) do
    held_opts =
      opts
      |> Keyword.take(@held_opts)
      |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

    {1, _} =
      Repo.insert_all("held_messages", [
        %{
          account_id: agent.account_id,
          agent_id: agent.id,
          subagent_id: subagent_id,
          content: content,
          opts: held_opts,
          inserted_at: DateTime.utc_now()
        }
      ])

    :ok
  end

  @doc "How many messages are held for `agent`."
  def held_count(%Agent{id: id}) do
    Repo.aggregate(from(h in "held_messages", where: h.agent_id == ^id), :count)
  end

  # Oldest first. A message whose conversation is busy stays held and is
  # retried by the next minutely pass; one that can never start (its
  # subagent archived) is dropped with a warning.
  defp deliver_held(agent) do
    from(h in "held_messages",
      where: h.agent_id == ^agent.id,
      order_by: [asc: h.id],
      select: %{id: h.id, account_id: h.account_id, subagent_id: h.subagent_id, content: h.content, opts: h.opts}
    )
    |> Repo.all()
    |> Enum.each(fn held ->
      opts = for {k, v} <- held.opts || %{}, key = held_opt(k), do: {key, v}

      case Norns.Subagents.Registry.send_message(held.account_id, held.subagent_id, held.content, opts) do
        {:error, reason} when reason in [:busy, :agent_paused] ->
          :ok

        result ->
          if match?({:error, _}, result),
            do: Logger.warning("Held message #{held.id} for agent #{agent.id} dropped: #{inspect(result)}")

          Repo.delete_all(from h in "held_messages", where: h.id == ^held.id)
      end
    end)
  end

  defp held_opt(key), do: Enum.find(@held_opts, &(Atom.to_string(&1) == key))

  defp flush_connections(agent) do
    from(m in Norns.Connections.Message,
      where: m.agent_id == ^agent.id and m.direction == "in" and m.status == "queued",
      distinct: true,
      select: {m.connection_id, m.conversation_key}
    )
    |> Repo.all()
    |> Enum.each(fn {connection_id, key} -> Norns.Connections.Router.flush(connection_id, key) end)
  end

  # -- spend caps --------------------------------------------------------------

  @doc """
  What `agent_id` has spent since `since`: `%{usd: Decimal, unpriced: [...]}`
  as `Norns.Runs.Cost.of_usages/1` returns it.
  """
  def spend(account_id, agent_id, %DateTime{} = since) do
    RunEvent
    |> join(:inner, [e], r in Run, on: r.id == e.run_id)
    |> where([e, r], e.account_id == ^account_id and r.account_id == ^account_id and r.agent_id == ^agent_id)
    |> priced_since(since)
  end

  @doc """
  What every Agent a creator key made has spent since `since`, together:
  one person's spend, when an app gives each of its users a key.
  """
  def key_spend(account_id, key_id, %DateTime{} = since) do
    RunEvent
    |> join(:inner, [e], r in Run, on: r.id == e.run_id)
    |> join(:inner, [e, r], a in Agent, on: a.id == r.agent_id)
    |> where([e, r, a], e.account_id == ^account_id and r.account_id == ^account_id and a.created_by_key_id == ^key_id)
    |> priced_since(since)
  end

  defp priced_since(query, since) do
    query
    |> where([e], e.event_type in @llm_events and e.inserted_at >= ^since)
    |> group_by([e], fragment("?->>'model'", e.payload))
    |> select([e], {
      fragment("?->>'model'", e.payload),
      %{
        "input_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'input_tokens')::bigint, 0)", e.payload)), :integer),
        "output_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'output_tokens')::bigint, 0)", e.payload)), :integer),
        "cache_read_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'cache_read_tokens')::bigint, 0)", e.payload)), :integer),
        "cache_write_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'cache_write_tokens')::bigint, 0)", e.payload)), :integer)
      }
    })
    |> Repo.all()
    |> Cost.of_usages()
  end

  @doc "The start and end of the current UTC hour and day."
  def windows(now \\ DateTime.utc_now()) do
    hour = %{now | minute: 0, second: 0, microsecond: {0, 6}}
    day = %{hour | hour: 0}

    %{
      hourly: {hour, DateTime.add(hour, 3600, :second)},
      daily: {day, DateTime.add(day, 86_400, :second)}
    }
  end

  @doc """
  The Agent's spend in each capped window, with the cap: a list of
  `%{window: :hourly | :daily, spent: usd, cap: usd, unpriced: [...], resets_at:}`.
  Every window is listed with `all: true`, capped or not (for the Agent page).
  """
  def usage(%Agent{} = agent, opts \\ []) do
    all? = Keyword.get(opts, :all, false)
    windows = windows()

    [hourly: agent.hourly_cap_usd, daily: agent.daily_cap_usd]
    |> Enum.filter(fn {_w, cap} -> all? or not is_nil(cap) end)
    |> Enum.map(fn {window, cap} ->
      {from, to} = windows[window]
      %{usd: spent, unpriced: unpriced} = spend(agent.account_id, agent.id, from)
      %{window: window, spent: spent, cap: cap, unpriced: unpriced, resets_at: to}
    end)
  end

  @doc """
  Check `agent_id`'s spend against its caps before an LLM call. `:ok`, or
  `{:over, window}` with the first window at or over its cap (the daily
  window first: it pauses longer).
  """
  def check_budget(account_id, agent_id) do
    case Repo.get_by(Agent, id: agent_id, account_id: account_id) do
      %Agent{} = agent ->
        with :ok <- over(usage(agent)), do: check_key_budget(agent)

      nil ->
        :ok
    end
  end

  # The caps of the creator key that made the Agent, over all the Agents it
  # made: an app's user can't get round theirs by making more Agents.
  defp check_key_budget(%Agent{created_by_key_id: nil}), do: :ok

  defp check_key_budget(%Agent{created_by_key_id: key_id} = agent) do
    case Repo.get(Norns.Accounts.ApiKey, key_id) do
      %{hourly_cap_usd: nil, daily_cap_usd: nil} -> :ok
      %{} = key -> key |> key_usage(agent.account_id) |> Enum.map(&Map.put(&1, :scope, :key)) |> over()
      nil -> :ok
    end
  end

  defp over(usage) do
    usage
    |> Enum.sort_by(&(&1.window != :daily))
    |> Enum.find(&(Decimal.compare(&1.spent, &1.cap) != :lt))
    |> case do
      nil -> :ok
      over -> {:over, over}
    end
  end

  @doc """
  A creator key's spend in each window, over every Agent it made, with its
  caps: the same shape as `usage/2`. Every window with `all: true`.
  """
  def key_usage(key, account_id, opts \\ []) do
    all? = Keyword.get(opts, :all, false)
    windows = windows()

    [hourly: key.hourly_cap_usd, daily: key.daily_cap_usd]
    |> Enum.filter(fn {_w, cap} -> all? or not is_nil(cap) end)
    |> Enum.map(fn {window, cap} ->
      {from, to} = windows[window]
      %{usd: spent, unpriced: unpriced} = key_spend(account_id, key.id, from)
      %{window: window, spent: spent, cap: cap, unpriced: unpriced, resets_at: to}
    end)
  end

  @doc "The message a run fails with when `window` is over its cap."
  def budget_message(%{scope: :key, window: window, spent: spent, cap: cap, resets_at: resets_at}) do
    "Spend cap reached: the #{window_name(window)} cap for everything this person's agents run is $#{fmt(cap)}, " <>
      "spent $#{fmt(spent)}. The Agent is paused until #{resets_at |> DateTime.truncate(:second) |> DateTime.to_iso8601()} or until someone resumes it."
  end

  def budget_message(%{window: window, spent: spent, cap: cap, resets_at: resets_at}) do
    "Spend cap reached: #{window_name(window)} cap is $#{fmt(cap)}, spent $#{fmt(spent)}. " <>
      "The Agent is paused until #{resets_at |> DateTime.truncate(:second) |> DateTime.to_iso8601()} or until someone resumes it."
  end

  @doc "Pause the Agent because `over` (from `check_budget/2`) tripped."
  def pause_for_budget(account_id, agent_id, %{resets_at: resets_at}) do
    case Repo.get_by(Agent, id: agent_id, account_id: account_id) do
      %Agent{} = agent -> pause(agent, reason: "budget_exceeded", until: resets_at)
      nil -> {:error, :not_found}
    end
  end

  defp window_name(:hourly), do: "hourly"
  defp window_name(:daily), do: "daily"

  defp fmt(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)
end
