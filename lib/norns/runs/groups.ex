defmodule Norns.Runs.Groups do
  @moduledoc """
  Run groups: a set of runs in one Agent that can be listed and cancelled
  together, with an optional spend cap over the group's whole life.

  A run joins a group when it is started with `group_id` (the API's
  `POST /subagents/:id/messages`), and a child launched by a run in a group
  joins it too (`Norns.Runs.Run`), so the cap and the cancel cover the tree.

  Groups are a primitive for services built on Norns: a batch job, a swarm
  board, an import. Norns owns what must hold while nobody is watching:

    * the cap is checked before every LLM call of every run in the group
      (`Norns.Subagents.Process`), from the same usage and prices as the
      Agent's caps (`Norns.Agents.Control`). At or over it, the run fails
      with `budget_exceeded` and the group stops taking runs;
    * a group that is not `open` refuses new runs
      (`Norns.Subagents.Registry.send_message/4` returns
      `{:error, :group_closed}`);
    * cancelling a group cancels every run under way in it.

  How runs in a group are chosen, retried or joined is up to the service.
  """

  import Ecto.Query
  require Logger

  alias Norns.Repo
  alias Norns.Runs.{Cost, Group, Run, RunEvent}

  @active ["pending", "running", "waiting"]
  @llm_events ["llm_response", "context_compacted"]

  @doc "Create a group in `agent`. `attrs`: `name`, `budget_usd`, `metadata`."
  def create_group(%Norns.Agents.Agent{} = agent, attrs, by \\ nil) do
    attrs = stringify(attrs)

    %Group{}
    |> Group.changeset(%{
      account_id: agent.account_id,
      agent_id: agent.id,
      name: attrs["name"],
      budget_usd: attrs["budget_usd"],
      metadata: attrs["metadata"] || %{},
      created_by: by,
      status: "open"
    })
    |> Repo.insert()
  end

  def get_group(account_id, id), do: Repo.get_by(Group, id: id, account_id: account_id)

  @doc "An Agent's groups, newest first. Options: `:status`, `:limit` (default 50)."
  def list_groups(account_id, agent_id, opts \\ []) do
    from(g in Group,
      where: g.account_id == ^account_id and g.agent_id == ^agent_id,
      order_by: [desc: g.id]
    )
    |> then(fn q ->
      case Keyword.get(opts, :status) do
        nil -> q
        status -> where(q, [g], g.status == ^status)
      end
    end)
    |> limit(^Keyword.get(opts, :limit, 50))
    |> Repo.all()
  end

  @doc """
  Change a group's `name`, `metadata` or `budget_usd`. Raising the budget of
  an `over_budget` group above what it has spent reopens it.
  """
  def update_group(%Group{} = group, attrs) do
    attrs = stringify(attrs) |> Map.take(["name", "metadata", "budget_usd"])

    with {:ok, group} <- group |> Group.changeset(attrs) |> Repo.update() do
      if group.status == "over_budget" and check_budget(group) == :ok,
        do: set_status(group, "open"),
        else: {:ok, group}
    end
  end

  @doc "Stop taking new runs; runs under way finish."
  def close(%Group{status: "open"} = group), do: set_status(group, "closed")
  def close(%Group{} = group), do: {:ok, group}

  @doc "Stop taking new runs and cancel every run under way in the group."
  def cancel(%Group{} = group) do
    {:ok, group} =
      if group.status == "cancelled", do: {:ok, group}, else: set_status(group, "cancelled")

    cancel_active_runs(group)
    {:ok, group}
  end

  @doc "Whether `group_id` takes new runs: `:ok`, or `{:error, :group_closed | :group_not_found}`."
  def accepting(nil), do: :ok

  def accepting(group_id) do
    case Repo.get(Group, group_id) do
      %Group{status: "open"} -> :ok
      %Group{} -> {:error, :group_closed}
      nil -> {:error, :group_not_found}
    end
  end

  @doc "What the group's runs have spent over its life: `%{usd:, unpriced:}` as `Norns.Runs.Cost.of_usages/1` returns it."
  def spend(%Group{id: group_id, account_id: account_id}) do
    RunEvent
    |> join(:inner, [e], r in Run, on: r.id == e.run_id)
    |> where(
      [e, r],
      e.account_id == ^account_id and r.account_id == ^account_id and r.group_id == ^group_id
    )
    |> where([e], e.event_type in @llm_events)
    |> group_by([e], fragment("?->>'model'", e.payload))
    |> select([e], {
      fragment("?->>'model'", e.payload),
      %{
        "input_tokens" =>
          type(
            sum(fragment("COALESCE((?->'usage'->>'input_tokens')::bigint, 0)", e.payload)),
            :integer
          ),
        "output_tokens" =>
          type(
            sum(fragment("COALESCE((?->'usage'->>'output_tokens')::bigint, 0)", e.payload)),
            :integer
          ),
        "cache_read_tokens" =>
          type(
            sum(fragment("COALESCE((?->'usage'->>'cache_read_tokens')::bigint, 0)", e.payload)),
            :integer
          ),
        "cache_write_tokens" =>
          type(
            sum(fragment("COALESCE((?->'usage'->>'cache_write_tokens')::bigint, 0)", e.payload)),
            :integer
          )
      }
    })
    |> Repo.all()
    |> Cost.of_usages()
  end

  @doc "Runs in the group by status: `%{\"running\" => 3, \"completed\" => 12, ...}`."
  def counts(%Group{id: group_id}) do
    from(r in Run,
      where: r.group_id == ^group_id,
      group_by: r.status,
      select: {r.status, count(r.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "The group's runs, newest first. Options: `:status`, `:limit` (default 100)."
  def runs(%Group{id: group_id, account_id: account_id}, opts \\ []) do
    from(r in Run,
      where: r.account_id == ^account_id and r.group_id == ^group_id,
      order_by: [desc: r.id]
    )
    |> then(fn q ->
      case Keyword.get(opts, :status) do
        nil -> q
        status -> where(q, [r], r.status == ^status)
      end
    end)
    |> limit(^Keyword.get(opts, :limit, 100))
    |> Repo.all()
  end

  @doc """
  Check a group's spend against its budget before an LLM call: `:ok`, or
  `{:over, %{group:, spent:, budget:}}`. A group that is already
  `over_budget` is over without summing again.
  """
  def check_budget(nil), do: :ok

  def check_budget(group_id) when is_integer(group_id) do
    case Repo.get(Group, group_id) do
      nil -> :ok
      group -> check_budget(group)
    end
  end

  def check_budget(%Group{budget_usd: nil}), do: :ok

  def check_budget(%Group{budget_usd: %Decimal{} = budget} = group) do
    spent = spend(group).usd

    if Decimal.compare(spent, budget) != :lt,
      do: {:over, %{group: group, spent: spent, budget: budget}},
      else: :ok
  end

  @doc "The message a run fails with when its group is over budget."
  def budget_message(%{group: group, spent: spent, budget: budget}) do
    label = if group.name, do: "#{group.id} (#{group.name})", else: "#{group.id}"
    spent_usd = "$" <> fmt(spent)
    budget_usd = "$" <> fmt(budget)

    "Run group #{label} reached its budget: spent #{spent_usd} of #{budget_usd}. " <>
      "The group takes no new runs until its budget is raised."
  end

  @doc "Mark the group over budget, so it takes no new runs."
  def mark_over_budget(%{group: %Group{} = group}) do
    case Repo.get(Group, group.id) do
      %Group{status: "open"} = fresh -> set_status(fresh, "over_budget")
      %Group{} = fresh -> {:ok, fresh}
      nil -> {:error, :not_found}
    end
  end

  defp set_status(group, status) do
    closed_at = if status == "open", do: nil, else: group.closed_at || DateTime.utc_now()
    group |> Ecto.Changeset.change(status: status, closed_at: closed_at) |> Repo.update()
  end

  defp cancel_active_runs(group) do
    from(r in Run,
      where: r.account_id == ^group.account_id and r.group_id == ^group.id and r.status in @active
    )
    |> Repo.all()
    |> Enum.each(fn run ->
      case Norns.Runs.Cancel.cancel(run) do
        {:error, reason} when reason != :finished ->
          Logger.warning(
            "Run group #{group.id}: could not cancel run #{run.id}: #{inspect(reason)}"
          )

        _ ->
          :ok
      end
    end)
  end

  defp fmt(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)

  defp stringify(attrs) when is_map(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
end
