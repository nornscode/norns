defmodule Norns.Runs.Story do
  @moduledoc """
  The story of a request: the run a front door started, and every run it
  caused after that, across sub-agents and days.

  A run's cause is its `origin_run_id` (`launch_agent`, or a tool that sent
  a message on the run's behalf), else its `parent_run_id` for runs from
  before origins were recorded. The story is the tree under the first run
  with no cause, so any run of a request opens the same story.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runs.Run

  # A runaway loop of reminders shouldn't make the page unreadable.
  @max_runs 200
  @max_ancestors 50

  defstruct root: nil, entries: [], truncated?: false

  @type entry :: %{run: Run.t(), depth: non_neg_integer()}
  @type t :: %__MODULE__{root: Run.t(), entries: [entry()], truncated?: boolean()}

  @doc "The story `run` belongs to, oldest first, each run under the run that caused it."
  @spec for_run(Run.t()) :: t()
  def for_run(%Run{} = run) do
    root = root(run, @max_ancestors)
    {runs, truncated?} = descendants(root)
    %__MODULE__{root: root, entries: order(root, runs), truncated?: truncated?}
  end

  @doc "The run that caused `run`, or nil."
  def cause_id(%Run{} = run), do: run.origin_run_id || run.parent_run_id

  defp root(run, 0), do: run

  defp root(run, budget) do
    with id when not is_nil(id) <- cause_id(run),
         %Run{account_id: account_id} = cause when account_id == run.account_id <- Repo.get(Run, id) do
      root(cause, budget - 1)
    else
      _ -> run
    end
  end

  # Breadth first, one query per generation.
  defp descendants(root) do
    preload = fn runs -> Repo.preload(runs, :subagent) end
    walk([root.id], root.account_id, preload.([root]), preload)
  end

  defp walk([], _account_id, acc, _preload), do: {acc, false}

  defp walk(ids, account_id, acc, preload) do
    room = @max_runs - length(acc)

    children =
      Repo.all(
        from r in Run,
          where: r.account_id == ^account_id and coalesce(r.origin_run_id, r.parent_run_id) in ^ids,
          order_by: [asc: r.inserted_at, asc: r.id],
          limit: ^(room + 1)
      )

    cond do
      children == [] -> {acc, false}
      length(children) > room -> {acc ++ preload.(Enum.take(children, room)), true}
      true -> walk(Enum.map(children, & &1.id), account_id, acc ++ preload.(children), preload)
    end
  end

  # Depth first, each run's children in the order they started.
  defp order(root, runs) do
    by_cause = runs |> Enum.reject(&(&1.id == root.id)) |> Enum.group_by(&cause_id/1)
    root = Enum.find(runs, &(&1.id == root.id))
    visit(root, 0, by_cause)
  end

  defp visit(run, depth, by_cause) do
    # Already oldest first: each generation was queried in start order.
    children = Map.get(by_cause, run.id, [])
    [%{run: run, depth: depth} | Enum.flat_map(children, &visit(&1, depth + 1, by_cause))]
  end
end
