defmodule Norns.Tools.Health do
  @moduledoc """
  Per-tool health: one `CallStat` row per tool result, and a per-tool summary
  over a window. Recording is best effort: a failed insert is logged, never
  allowed to disturb the run that produced the result.
  """

  import Ecto.Query
  require Logger

  alias Norns.Repo
  alias Norns.Tools.CallStat

  # Rough chars-per-token for an estimate that needs no tokenizer. The LLM
  # worker owns tokenization; this is only for spotting the heavy tools.
  @bytes_per_token 4

  # How much of a failed call's result the recent-calls list shows.
  @error_chars 500

  @doc """
  Records one tool result. `attrs` carries the run's ids, the tool `name`,
  `status`, `content` (measured here, not stored), and optionally
  `duration_ms` and `context_tokens`.
  """
  def record(attrs) do
    bytes = content_bytes(Map.get(attrs, :content))

    attrs =
      attrs
      |> Map.delete(:content)
      |> Map.put(:result_bytes, bytes)
      |> Map.put(:result_tokens, div(bytes + @bytes_per_token - 1, @bytes_per_token))

    case %CallStat{} |> CallStat.changeset(attrs) |> Repo.insert() do
      {:ok, stat} -> {:ok, stat}
      {:error, changeset} -> log_failure(changeset)
    end
  rescue
    e -> log_failure(e)
  end

  defp log_failure(reason) do
    Logger.warning("Tool health not recorded: #{inspect(reason, limit: 5)}")
    {:error, reason}
  end

  @doc "Size in bytes of a tool result as it is stored."
  def content_bytes(nil), do: 0
  def content_bytes(content) when is_binary(content), do: byte_size(content)

  def content_bytes(content) do
    case Jason.encode(content) do
      {:ok, json} -> byte_size(json)
      _ -> content |> inspect() |> byte_size()
    end
  end

  @doc """
  One row per tool name for `account_id`, busiest first. Options: `:agents`
  (an agent scope, default `:all`), `:since` (a `DateTime`, default 7 days
  ago), `:subagent_id`, `:name` (one tool).
  """
  def summary(account_id, opts \\ []) do
    since = Keyword.get_lazy(opts, :since, fn -> DateTime.add(DateTime.utc_now(), -7, :day) end)

    CallStat
    |> where([s], s.account_id == ^account_id and s.inserted_at >= ^since)
    |> Norns.Agents.scope_query(Keyword.get(opts, :agents, :all))
    |> maybe_subagent(Keyword.get(opts, :subagent_id))
    |> maybe_name(Keyword.get(opts, :name))
    |> group_by([s], s.name)
    |> select([s], %{
      name: s.name,
      calls: count(s.id),
      errors: filter(count(s.id), s.status == "error"),
      timeouts: filter(count(s.id), s.status == "timeout"),
      duplicates: filter(count(s.id), s.status == "duplicate"),
      avg_ms: avg(s.duration_ms),
      max_ms: max(s.duration_ms),
      avg_bytes: avg(s.result_bytes),
      max_bytes: max(s.result_bytes),
      total_tokens: sum(s.result_tokens),
      avg_tokens: avg(s.result_tokens),
      # Average share of the context window one result of this tool takes.
      avg_context_share:
        fragment(
          "avg(?::float / NULLIF(?, 0))",
          s.result_tokens,
          s.context_tokens
        ),
      last_called_at: max(s.inserted_at)
    })
    |> order_by([s], desc: count(s.id))
    |> Repo.all()
    |> Enum.map(&normalize/1)
  end

  @doc """
  The latest calls of tool `name` in `account_id`, newest first: each with
  `run_id`, `subagent_name`, `status`, `duration_ms`, `result_bytes` and
  `inserted_at`. A call that did not succeed also carries `error` (what the
  tool returned, cut to #{@error_chars} characters) and `event_sequence` (its
  `tool_result` event in the run's log), read back from the run's events.
  Options: `:agents` (default `:all`), `:limit` (default 20).
  """
  def recent(account_id, name, opts \\ []) do
    CallStat
    |> where([s], s.account_id == ^account_id and s.name == ^name)
    |> Norns.Agents.scope_query(Keyword.get(opts, :agents, :all))
    |> join(:left, [s], a in assoc(s, :subagent))
    |> order_by([s], desc: s.inserted_at, desc: s.id)
    |> limit(^Keyword.get(opts, :limit, 20))
    |> select([s, a], %{
      id: s.id,
      run_id: s.run_id,
      tool_call_id: s.tool_call_id,
      subagent_name: a.name,
      status: s.status,
      duration_ms: s.duration_ms,
      result_bytes: s.result_bytes,
      inserted_at: s.inserted_at
    })
    |> Repo.all()
    |> with_errors(account_id)
  end

  # The stats row keeps only numbers; the error text lives in the run's
  # `tool_result` event, so look it up for the calls that failed.
  defp with_errors(calls, account_id) do
    failed = Enum.filter(calls, &(&1.status != "ok" and &1.run_id && &1.tool_call_id))

    results =
      if failed == [] do
        %{}
      else
        Norns.Runs.RunEvent
        |> where([e], e.account_id == ^account_id and e.event_type == "tool_result")
        |> where([e], e.run_id in ^Enum.uniq(Enum.map(failed, & &1.run_id)))
        |> where([e], fragment("?->>'tool_call_id'", e.payload) in ^Enum.map(failed, & &1.tool_call_id))
        |> select([e], {e.run_id, fragment("?->>'tool_call_id'", e.payload), e.sequence, fragment("?->'content'", e.payload)})
        |> Repo.all()
        |> Map.new(fn {run_id, call_id, seq, content} -> {{run_id, call_id}, {seq, content}} end)
      end

    Enum.map(calls, fn call ->
      {seq, content} = Map.get(results, {call.run_id, call.tool_call_id}, {nil, nil})

      call
      |> Map.put(:event_sequence, seq)
      |> Map.put(:error, error_text(content))
    end)
  end

  defp error_text(nil), do: nil
  defp error_text(content) when is_binary(content), do: cut(content)

  defp error_text(content) do
    case Jason.encode(content) do
      {:ok, json} -> cut(json)
      _ -> content |> inspect() |> cut()
    end
  end

  defp cut(text) do
    text = String.trim(text)
    if String.length(text) > @error_chars, do: String.slice(text, 0, @error_chars) <> "…", else: text
  end

  defp maybe_name(query, nil), do: query
  defp maybe_name(query, name), do: where(query, [s], s.name == ^name)

  defp maybe_subagent(query, nil), do: query
  defp maybe_subagent(query, subagent_id), do: where(query, [s], s.subagent_id == ^subagent_id)

  defp normalize(row) do
    failures = row.errors + row.timeouts

    row
    |> Map.put(:failures, failures)
    |> Map.put(:success_rate, if(row.calls > 0, do: (row.calls - failures) / row.calls, else: nil))
    |> Map.update!(:avg_ms, &to_int/1)
    |> Map.update!(:avg_bytes, &to_int/1)
    |> Map.update!(:avg_tokens, &to_int/1)
    |> Map.update!(:total_tokens, &(to_int(&1) || 0))
    |> Map.update!(:avg_context_share, &round_share/1)
  end

  defp to_int(nil), do: nil
  defp to_int(%Decimal{} = d), do: d |> Decimal.round(0) |> Decimal.to_integer()
  defp to_int(n) when is_float(n), do: round(n)
  defp to_int(n) when is_integer(n), do: n

  defp round_share(nil), do: nil
  defp round_share(f) when is_float(f), do: Float.round(f, 4)
end
