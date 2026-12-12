defmodule Norns.Tools.WorkerTools do
  @moduledoc """
  Keeps `Norns.Tools.WorkerTool` rows: what each worker advertised when it
  last joined, and when it was last connected.

  Best effort, like tool health: a failed write is logged and never refuses
  a worker's join.
  """

  import Ecto.Query
  require Logger

  alias Norns.Repo
  alias Norns.Tools.WorkerTool

  # A worker not seen for this long drops off the tools page.
  @keep_days 30

  @doc """
  Record the tools `worker_id` advertised on joining. Tools it no longer
  advertises are dropped, since the worker's own list is the truth; other
  workers' rows past `@keep_days` are pruned while we are here.
  """
  def record(account_id, worker_id, tools, opts \\ [])

  def record(account_id, worker_id, tools, opts) when is_integer(account_id) and is_list(tools) do
    now = DateTime.utc_now()
    gard_id = Keyword.get(opts, :gard)
    agent_ids = Norns.Agents.to_column(Keyword.get(opts, :agents, :all))

    rows =
      tools
      |> Enum.uniq_by(& &1["name"])
      |> Enum.map(fn tool ->
        %{
          account_id: account_id,
          worker_id: worker_id,
          name: tool["name"],
          pack: tool["pack"],
          description: tool["description"] || "",
          input_schema: tool["input_schema"] || %{},
          side_effect: tool["side_effect"] == true,
          definition_hash: definition_hash(tool),
          gard_id: gard_id,
          agent_ids: agent_ids,
          first_seen_at: now,
          last_seen_at: now
        }
      end)

    names = Enum.map(rows, & &1.name)

    Repo.transaction(fn ->
      Repo.delete_all(from t in WorkerTool, where: t.account_id == ^account_id and t.worker_id == ^worker_id and t.name not in ^names)

      Repo.delete_all(
        from t in WorkerTool, where: t.account_id == ^account_id and t.last_seen_at < ^DateTime.add(now, -@keep_days, :day)
      )

      Repo.insert_all(WorkerTool, rows,
        on_conflict: {:replace_all_except, [:id, :first_seen_at]},
        conflict_target: [:account_id, :worker_id, :name]
      )
    end)

    :ok
  rescue
    e -> log_failure(e)
  end

  def record(_account_id, _worker_id, _tools, _opts), do: :ok

  @doc "Mark `worker_id`'s tools as seen now: called as the worker leaves."
  def touch(account_id, worker_id) when is_integer(account_id) do
    Repo.update_all(
      from(t in WorkerTool, where: t.account_id == ^account_id and t.worker_id == ^worker_id),
      set: [last_seen_at: DateTime.utc_now()]
    )

    :ok
  rescue
    e -> log_failure(e)
  end

  def touch(_account_id, _worker_id), do: :ok

  @doc "Every recorded tool row for `account_id`."
  def list(account_id) do
    Repo.all(from t in WorkerTool, where: t.account_id == ^account_id, order_by: [asc: t.name, asc: t.worker_id])
  end

  @doc """
  A short fingerprint of what a model and a caller see of a tool: two
  workers with the same one serve the same tool.
  """
  def definition_hash(tool) do
    {tool["description"] || "", tool["input_schema"] || %{}, tool["pack"], tool["side_effect"] == true}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp log_failure(reason) do
    Logger.warning("Worker tools not recorded: #{inspect(reason, limit: 5)}")
    :ok
  end
end
