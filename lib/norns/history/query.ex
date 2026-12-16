defmodule Norns.History.Query do
  @moduledoc """
  Read-only SQL over one Agent's history: the `history_query` built-in.

  The model writes a SELECT against four views — `runs`, `events`,
  `conversations`, `subagents` (schema `history`, see the
  `AddHistoryQueryViews` migration). Postgres, not this module, keeps it in
  scope:

    * The SQL runs on its own pool, logged in as a role whose only grants are
      SELECT on those views. It can read no table, so naming `public.runs`
      or `accounts` is a permission error.
    * Each view shows only rows the current grant covers. Before the query,
      core writes a grant (account, Agent ids, a 60 second expiry) under a
      random token and the reader connection sets that token for its
      transaction. The reader cannot read `history.grants`, so it cannot find
      another query's token, and the grant is deleted when the query ends.
    * The transaction is READ ONLY with a statement timeout, the SQL is one
      statement wrapped as a subquery, and rows and cell sizes are capped.

  Off unless configured: set `HISTORY_DATABASE_URL` to a login that is a
  member of `norns_history_reader` (see `docs/history.md`). While it is off
  the tool is not offered.
  """

  require Logger

  alias Norns.Repo

  @pool __MODULE__.Pool
  @max_rows 100
  @max_cell 2_000
  @max_sql 10_000
  @timeout_ms 5_000
  @grant_ttl_s 60

  @views %{
    "runs" =>
      "id, subagent, conversation (key), status, trigger_type, task (opening message), output, error, parent_run_id, origin_run_id, origin, input_tokens, output_tokens, started_at, updated_at",
    "events" =>
      "run_id, sequence, event_type, tool (tool_call/tool_result), is_error (tool_result), text (plaintext of the event, null for envelope-only events), payload (jsonb, the raw event), at",
    "conversations" => "id, key, subagent, title, summary, message_count, started_at, updated_at",
    "subagents" => "id, name, purpose, created_at"
  }

  @doc "Child spec for the reader pool, or nil when `history_query` is not configured."
  def child_spec_or_nil do
    case url() do
      nil ->
        nil

      url ->
        opts = Ecto.Repo.Supervisor.parse_url(url)

        Supervisor.child_spec(
          {Postgrex,
           opts
           |> Keyword.put(:name, @pool)
           |> Keyword.put(:pool_size, config(:pool_size, 2))
           |> Keyword.put(:backoff_type, :exp)},
          id: @pool
        )
    end
  end

  @doc "Whether `history_query` can run here."
  def available?, do: url() != nil and Process.whereis(@pool) != nil

  @doc "The views the model may query, or that the tool is off."
  def describe do
    if available?() do
      %{
        "tool" => "history_query",
        "available" => true,
        "views" => @views,
        "rules" => "One SELECT (WITH is fine). Read only, #{div(@timeout_ms, 1000)}s timeout, first #{@max_rows} rows, cells cut at #{@max_cell} characters. Postgres SQL; payload is jsonb (payload ->> 'name')."
      }
    else
      %{"tool" => "history_query", "available" => false}
    end
  end

  @doc """
  Run `sql` over the history of `agents` (a list of Agent ids) in the account.

  Returns `{:ok, %{"columns" => [...], "rows" => [[...]], "truncated" => bool}}`
  or `{:error, reason}`, where reason is a code (`"history_query_unavailable"`,
  `"sql_required"`, `"sql_too_long"`) or Postgres's own error message, which
  the model can act on.
  """
  def run(account_id, sql, agents) when is_list(agents) do
    with true <- available?() || {:error, "history_query_unavailable"},
         {:ok, sql} <- clean(sql) do
      token = 24 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
      grant!(token, account_id, agents)

      try do
        execute(token, sql)
      after
        Repo.query!("DELETE FROM history.grants WHERE token = $1 OR expires_at < now()", [token])
      end
    end
  end

  def run(_account_id, _sql, _agents), do: {:error, "history_query_unavailable"}

  defp grant!(token, account_id, agents) do
    Repo.query!(
      "INSERT INTO history.grants (token, account_id, agent_ids, expires_at) VALUES ($1, $2, $3, now() + make_interval(secs => $4))",
      [token, account_id, agents, @grant_ttl_s]
    )
  end

  defp execute(token, sql) do
    result =
      Postgrex.transaction(
        @pool,
        fn conn ->
          Postgrex.query!(conn, "SET TRANSACTION READ ONLY", [])
          Postgrex.query!(conn, "SET LOCAL statement_timeout = #{@timeout_ms}", [])
          Postgrex.query!(conn, "SET LOCAL search_path = history, pg_catalog", [])
          Postgrex.query!(conn, "SELECT set_config('norns.history_token', $1, true)", [token])

          # A subquery admits one SELECT and nothing else; the newline keeps a
          # trailing `--` comment from swallowing the wrapper.
          case Postgrex.query(conn, "SELECT * FROM (\n#{sql}\n) AS q LIMIT #{@max_rows + 1}", []) do
            {:ok, result} -> result
            {:error, error} -> Postgrex.rollback(conn, error)
          end
        end,
        timeout: @timeout_ms + 2_000
      )

    case result do
      {:ok, %Postgrex.Result{columns: columns, rows: rows}} ->
        {:ok,
         %{
           "columns" => columns,
           "rows" => rows |> Enum.take(@max_rows) |> Enum.map(fn row -> Enum.map(row, &cell/1) end),
           "truncated" => length(rows) > @max_rows
         }}

      {:error, %Postgrex.Error{postgres: %{message: message}}} ->
        {:error, message}

      {:error, %{__exception__: true} = error} ->
        {:error, Exception.message(error)}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("history_query failed: #{Exception.message(error)}")
      {:error, Exception.message(error)}
  end

  defp clean(sql) when is_binary(sql) do
    sql = sql |> String.trim() |> String.trim_trailing(";") |> String.trim()

    cond do
      sql == "" -> {:error, "sql_required"}
      byte_size(sql) > @max_sql -> {:error, "sql_too_long"}
      true -> {:ok, sql}
    end
  end

  defp clean(_), do: {:error, "sql_required"}

  defp cell(nil), do: nil
  defp cell(value) when is_boolean(value) or is_number(value), do: value
  defp cell(%Decimal{} = d), do: Decimal.to_string(d)
  defp cell(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp cell(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp cell(%Date{} = d), do: Date.to_iso8601(d)
  defp cell(%Time{} = t), do: Time.to_iso8601(t)

  defp cell(value) when is_binary(value) do
    if String.valid?(value), do: truncate(value), else: "[binary]"
  end

  defp cell(value) when is_map(value) or is_list(value) do
    value |> Jason.encode!() |> truncate()
  rescue
    _ -> inspect(value) |> truncate()
  end

  defp cell(value), do: value |> inspect() |> truncate()

  defp truncate(s) when byte_size(s) <= @max_cell, do: s
  defp truncate(s), do: String.slice(s, 0, @max_cell) <> "…"

  defp url, do: config(:url, nil)

  defp config(key, default) do
    :norns |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end
end
