defmodule Norns.Runs.Outcomes do
  @moduledoc """
  How a run turned out, recorded after the fact.

  An outcome is an `outcome` event appended to the run's log, usually long
  after the run ended: a person marks a reply good or bad, a worker reports
  that a suggested post performed, a Slack user puts a thumbs-down on the
  agent's message (`Norns.Connections.Feedback`). A run can have several;
  the newest is the run's current outcome for filtering and sorting.

  Payload:

    * `"label"` (required) — a short word the app chooses: `good`, `bad`,
      `performed`, `positive`, `edited`
    * `"score"` — optional number, higher is better; Norns imposes no scale
    * `"text"` — optional note, searchable through the history tools
    * `"by"` — who recorded it: `%{"kind" => "api" | "dashboard" | "connection", ...}`
    * `"key"` — optional; a second outcome with the same key on the same run
      is not recorded again (the first is returned)

  Outcome events are inert for the run itself: replay, fork and the
  failure inspector skip them.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runs
  alias Norns.Runs.{Run, RunEvent}

  @max_label 64
  @max_text 4_000
  @max_key 200

  @doc """
  Record an outcome on `run`. `attrs` takes string or atom keys: `label`,
  `score`, `text`, `key`, `by`.

  Returns `{:ok, event}` (the existing event when `key` repeats), or
  `{:error, message}` for invalid input.
  """
  def record(%Run{} = run, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with {:ok, payload} <- payload(attrs) do
      case payload["key"] && find_by_key(run.id, payload["key"]) do
        %RunEvent{} = existing ->
          {:ok, existing}

        _ ->
          case Runs.append_event(run, %{event_type: "outcome", source: "user", payload: payload}) do
            {:ok, event} ->
              Runs.broadcast_activity(run, :outcome)
              {:ok, event}

            {:error, %Ecto.Changeset{} = changeset} ->
              {:error, inspect(changeset.errors)}

            {:error, reason} ->
              {:error, inspect(reason)}
          end
      end
    end
  end

  @doc "A run's outcomes, oldest first."
  def list(run_id) do
    Repo.all(
      from e in RunEvent,
        where: e.run_id == ^run_id and e.event_type == "outcome",
        order_by: [asc: e.sequence]
    )
  end

  @doc """
  The newest outcome of each run, by run id: `%{run_id => %{"label", "score"}}`.
  Runs with none are absent.
  """
  def latest_by_run([]), do: %{}

  def latest_by_run(run_ids) when is_list(run_ids) do
    Repo.all(
      from e in RunEvent,
        where: e.run_id in ^run_ids and e.event_type == "outcome",
        distinct: e.run_id,
        order_by: [asc: e.run_id, desc: e.sequence],
        select: {e.run_id, %{"label" => fragment("? ->> 'label'", e.payload), "score" => fragment("? -> 'score'", e.payload)}}
    )
    |> Map.new()
  end

  @doc "The outcome labels recorded in the account, most used first."
  def labels(account_id, agents \\ :all) do
    runs = Run |> where([r], r.account_id == ^account_id) |> Norns.Agents.scope_query(agents) |> select([r], %{id: r.id})

    Repo.all(
      from e in RunEvent,
        join: r in subquery(runs),
        on: r.id == e.run_id,
        where: e.account_id == ^account_id and e.event_type == "outcome",
        group_by: fragment("? ->> 'label'", e.payload),
        order_by: [desc: count(e.id), asc: fragment("? ->> 'label'", e.payload)],
        limit: 50,
        select: fragment("? ->> 'label'", e.payload)
    )
  end

  @doc """
  Narrow a runs query by outcome: a label (runs whose newest outcome has
  it), `:any` (runs with an outcome) or `:none` (runs without). `nil`
  leaves it alone.
  """
  def filter(query, nil), do: query

  def filter(query, :any) do
    where(query, [r], exists(from e in RunEvent, where: e.run_id == parent_as(:run).id and e.event_type == "outcome", select: 1))
  end

  def filter(query, :none) do
    where(query, [r], not exists(from e in RunEvent, where: e.run_id == parent_as(:run).id and e.event_type == "outcome", select: 1))
  end

  def filter(query, label) when is_binary(label) do
    where(query, [r], subquery(latest_label_query()) == ^label)
  end

  # The newest outcome label of the run bound as `:run`.
  defp latest_label_query do
    from e in RunEvent,
      where: e.run_id == parent_as(:run).id and e.event_type == "outcome",
      order_by: [desc: e.sequence],
      limit: 1,
      select: fragment("? ->> 'label'", e.payload)
  end

  @doc """
  Whether an outcome reads as good, bad or neither, for colouring it: a
  score above or below zero decides; without one, a few common labels do.
  """
  def tone(%{"score" => s}) when is_number(s) and s > 0, do: :good
  def tone(%{"score" => s}) when is_number(s) and s < 0, do: :bad

  def tone(%{"label" => label}) when is_binary(label) do
    cond do
      String.downcase(label) in ~w(good positive success succeeded performed approved accepted helpful yes) -> :good
      String.downcase(label) in ~w(bad negative failure failed rejected unhelpful wrong no) -> :bad
      true -> :neutral
    end
  end

  def tone(_), do: :neutral

  @doc false
  def payload(attrs) do
    with {:ok, label} <- label(attrs["label"]),
         {:ok, score} <- score(attrs["score"]),
         {:ok, text} <- text(attrs["text"]),
         {:ok, key} <- key(attrs["key"]) do
      by = if is_map(attrs["by"]), do: attrs["by"], else: %{"kind" => "api"}

      {:ok,
       %{"label" => label, "score" => score, "text" => text, "key" => key, "by" => by}
       |> Map.reject(fn {_k, v} -> is_nil(v) end)}
    end
  end

  defp label(label) when is_binary(label) do
    label = String.trim(label)

    cond do
      label == "" -> {:error, "label is required"}
      String.length(label) > @max_label -> {:error, "label must be at most #{@max_label} characters"}
      true -> {:ok, label}
    end
  end

  defp label(_), do: {:error, "label is required"}

  defp score(nil), do: {:ok, nil}
  defp score(n) when is_number(n), do: {:ok, n}

  defp score(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {n, ""} -> {:ok, if(n == trunc(n), do: trunc(n), else: n)}
      _ -> if String.trim(s) == "", do: {:ok, nil}, else: {:error, "score must be a number"}
    end
  end

  defp score(_), do: {:error, "score must be a number"}

  defp text(nil), do: {:ok, nil}
  defp text(t) when is_binary(t), do: {:ok, if(String.trim(t) == "", do: nil, else: String.slice(t, 0, @max_text))}
  defp text(_), do: {:error, "text must be a string"}

  defp key(nil), do: {:ok, nil}
  defp key(k) when is_binary(k) and k != "", do: {:ok, String.slice(k, 0, @max_key)}
  defp key(_), do: {:error, "key must be a non-empty string"}

  defp find_by_key(run_id, key) do
    Repo.one(
      from e in RunEvent,
        where: e.run_id == ^run_id and e.event_type == "outcome",
        where: fragment("? ->> 'key' = ?", e.payload, ^key),
        limit: 1
    )
  end
end
