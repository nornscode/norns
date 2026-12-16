defmodule Norns.History do
  @moduledoc """
  Memory as search over the run log: the `history_describe`,
  `history_search` and `history_query` built-ins.

  Norns already keeps every run's log forever (`run_events`). Rather than a
  separate memory store that something has to decide what to write into,
  a subagent remembers by looking things up in that log, the way it would
  grep a repository. Three tools, from cheap to general:

    * `describe/2` — what history there is: subagents, run counts, the date
      range, conversations, event types, and how to query it
    * `search/3` — full-text search over what was said and done: messages,
      model replies, tool calls and results, outputs, errors, questions,
      outcomes; each hit carries its run's newest outcome
      (Postgres `websearch_to_tsquery` over `norns_event_text/2`)
    * `Norns.History.Query` — structured queries (filters, group by, counts)
      as JSON; the model never writes SQL

  Every read is scoped to the caller's account and Agent: a subagent sees the
  runs of every subagent in its own Agent and nothing else. Content a worker
  encrypted is opaque to core and is neither indexed nor matched.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runs.{Run, RunEvent}

  @default_limit 10
  @max_limit 50
  @searchable ~w(user_message llm_response tool_call tool_result run_completed run_failed waiting_for_user user_response outcome)
  # ts_headline reads the whole text; cap what it reads per hit.
  @headline_chars 20_000

  @doc "Event types whose text `search/3` matches. A run's opening message matches as `task`."
  def searchable_event_types, do: ["task" | @searchable]

  @doc """
  What history the scope holds. Returns `{:ok, map}`.
  """
  def describe(account_id, agents) do
    runs = scoped_runs(account_id, agents)

    totals =
      Repo.one(
        from r in runs,
          select: %{
            runs: count(r.id),
            first_run_at: min(r.inserted_at),
            last_run_at: max(r.inserted_at),
            conversations: count(r.conversation_id, :distinct)
          }
      )

    subagents =
      Repo.all(
        from r in runs,
          join: s in assoc(r, :subagent),
          group_by: s.name,
          order_by: [desc: max(r.inserted_at)],
          select: %{"name" => s.name, "runs" => count(r.id), "last_run_at" => max(r.inserted_at)}
      )

    events =
      Repo.all(
        from e in RunEvent,
          join: r in subquery(runs),
          on: r.id == e.run_id,
          where: e.account_id == ^account_id,
          group_by: e.event_type,
          order_by: [desc: count(e.id)],
          select: %{"event_type" => e.event_type, "count" => count(e.id)}
      )

    {:ok,
     %{
       "runs" => totals.runs,
       "first_run_at" => totals.first_run_at,
       "last_run_at" => totals.last_run_at,
       "conversations" => totals.conversations,
       "subagents" => subagents,
       "events" => events,
       "outcome_labels" => Norns.Runs.Outcomes.labels(account_id, agents),
       "search" => %{
         "tool" => "history_search",
         "matches" => searchable_event_types(),
         "syntax" => ~s(web search style: words, "exact phrase", OR, -exclude)
       },
       "query" => Norns.History.Query.describe()
     }}
  end

  @doc """
  Full-text search. Arguments (string keys, as the model sends them):

    * `"query"` (required) — web-search syntax: words, `"phrases"`, `OR`, `-word`
    * `"agent_name"` — only runs of this subagent
    * `"run_id"` — only this run
    * `"conversation"` — only runs in the conversation with this key
    * `"event_types"` — only these (see `searchable_event_types/0`)
    * `"since"`, `"until"` — ISO 8601 bounds on when the event happened
    * `"limit"` — default #{@default_limit}, max #{@max_limit}

  Hits come best match first, each with its run, sequence, event type, time,
  subagent, conversation key and a highlighted snippet.

  Returns `{:ok, %{"hits" => [...]}}` or `{:error, reason}`.
  """
  def search(account_id, args, agents) when is_map(args) do
    with {:ok, q} <- required_query(args["query"]),
         {:ok, since} <- parse_time(args["since"]),
         {:ok, until} <- parse_time(args["until"]),
         {:ok, types} <- parse_types(args["event_types"]),
         {:ok, run_id} <- parse_optional_id(args["run_id"]) do
      limit = limit(args["limit"])

      runs =
        account_id
        |> scoped_runs(agents)
        |> filter_subagent(args["agent_name"])
        |> filter_conversation(args["conversation"])
        |> then(fn query -> if run_id, do: where(query, [r], r.id == ^run_id), else: query end)

      event_hits = if types == :all or Enum.any?(types, &(&1 != "task")), do: event_hits(account_id, runs, q, types, since, until, limit), else: []
      task_hits = if types == :all or "task" in types, do: task_hits(runs, q, since, until, limit), else: []

      hits =
        (event_hits ++ task_hits)
        |> Enum.sort_by(&{&1.rank, DateTime.to_unix(&1.at, :microsecond)}, :desc)
        |> Enum.take(limit)

      outcomes = hits |> Enum.map(& &1.run_id) |> Enum.uniq() |> Norns.Runs.Outcomes.latest_by_run()

      {:ok, %{"hits" => Enum.map(hits, &format_hit(&1, outcomes[&1.run_id]))}}
    end
  end

  def search(account_id, _args, agents), do: search(account_id, %{}, agents)

  defp event_hits(account_id, runs, q, types, since, until, limit) do
    ranked =
      from e in RunEvent,
        join: r in subquery(runs),
        on: r.id == e.run_id,
        where: e.account_id == ^account_id,
        where: fragment("norns_event_text(?, ?) IS NOT NULL", e.event_type, e.payload),
        where:
          fragment(
            "to_tsvector('english', norns_event_text(?, ?)) @@ websearch_to_tsquery('english', ?)",
            e.event_type,
            e.payload,
            ^q
          ),
        select: %{
          id: e.id,
          rank:
            selected_as(
              fragment(
                "ts_rank(to_tsvector('english', norns_event_text(?, ?)), websearch_to_tsquery('english', ?))",
                e.event_type,
                e.payload,
                ^q
              ),
              :rank
            )
        },
        order_by: [desc: selected_as(:rank), desc: e.inserted_at],
        limit: ^limit

    ranked = if types == :all, do: ranked, else: where(ranked, [e], e.event_type in ^types)
    ranked = if since, do: where(ranked, [e], e.inserted_at >= ^since), else: ranked
    ranked = if until, do: where(ranked, [e], e.inserted_at <= ^until), else: ranked

    Repo.all(
      from h in subquery(ranked),
        join: e in RunEvent,
        on: e.id == h.id,
        join: r in Run,
        on: r.id == e.run_id,
        left_join: s in assoc(r, :subagent),
        left_join: c in assoc(r, :conversation),
        select: %{
          run_id: e.run_id,
          sequence: e.sequence,
          event_type: e.event_type,
          tool: fragment("CASE WHEN ? IN ('tool_call', 'tool_result') THEN ? ->> 'name' END", e.event_type, e.payload),
          at: e.inserted_at,
          agent: s.name,
          conversation: c.key,
          rank: h.rank,
          snippet:
            fragment(
              "ts_headline('english', left(norns_event_text(?, ?), ?), websearch_to_tsquery('english', ?), 'MaxWords=35, MinWords=15, StartSel=**, StopSel=**')",
              e.event_type,
              e.payload,
              @headline_chars,
              ^q
            )
        }
    )
  end

  defp task_hits(runs, q, since, until, limit) do
    ranked =
      from r in subquery(runs),
        where: fragment("? ->> 'user_message' IS NOT NULL", r.input),
        where: fragment("to_tsvector('english', ? ->> 'user_message') @@ websearch_to_tsquery('english', ?)", r.input, ^q),
        select: %{
          id: r.id,
          rank:
            selected_as(
              fragment("ts_rank(to_tsvector('english', ? ->> 'user_message'), websearch_to_tsquery('english', ?))", r.input, ^q),
              :rank
            )
        },
        order_by: [desc: selected_as(:rank), desc: r.inserted_at],
        limit: ^limit

    ranked = if since, do: where(ranked, [r], r.inserted_at >= ^since), else: ranked
    ranked = if until, do: where(ranked, [r], r.inserted_at <= ^until), else: ranked

    Repo.all(
      from h in subquery(ranked),
        join: r in Run,
        on: r.id == h.id,
        left_join: s in assoc(r, :subagent),
        left_join: c in assoc(r, :conversation),
        select: %{
          run_id: r.id,
          sequence: 0,
          event_type: "task",
          tool: nil,
          at: r.inserted_at,
          agent: s.name,
          conversation: c.key,
          rank: h.rank,
          snippet:
            fragment(
              "ts_headline('english', left(? ->> 'user_message', ?), websearch_to_tsquery('english', ?), 'MaxWords=35, MinWords=15, StartSel=**, StopSel=**')",
              r.input,
              @headline_chars,
              ^q
            )
        }
    )
  end

  # Each hit carries how its run turned out, when anyone said.
  defp format_hit(hit, outcome) do
    %{
      "run_id" => hit.run_id,
      "sequence" => hit.sequence,
      "event_type" => hit.event_type,
      "tool" => hit.tool,
      "at" => hit.at,
      "agent" => hit.agent,
      "conversation" => hit.conversation,
      "snippet" => hit.snippet,
      "outcome" => outcome && Map.reject(outcome, fn {_k, v} -> is_nil(v) end)
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc false
  def scoped_runs(account_id, agents) do
    Run
    |> where([r], r.account_id == ^account_id)
    |> Norns.Agents.scope_query(agents)
  end

  defp filter_subagent(query, name) when name in [nil, ""], do: query

  defp filter_subagent(query, name) when is_binary(name) do
    from r in query, join: s in assoc(r, :subagent), where: s.name == ^name
  end

  defp filter_subagent(query, _), do: query

  defp filter_conversation(query, key) when key in [nil, ""], do: query

  defp filter_conversation(query, key) when is_binary(key) do
    from r in query, join: c in assoc(r, :conversation), where: c.key == ^key
  end

  defp filter_conversation(query, _), do: query

  defp required_query(q) when is_binary(q) do
    case String.trim(q) do
      "" -> {:error, "query_required"}
      q -> {:ok, q}
    end
  end

  defp required_query(_), do: {:error, "query_required"}

  @doc false
  def parse_time(nil), do: {:ok, nil}
  def parse_time(""), do: {:ok, nil}

  def parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(value) do
          {:ok, date} -> {:ok, DateTime.new!(date, ~T[00:00:00], "Etc/UTC")}
          _ -> {:error, "invalid_time"}
        end
    end
  end

  def parse_time(_), do: {:error, "invalid_time"}

  defp parse_types(nil), do: {:ok, :all}
  defp parse_types([]), do: {:ok, :all}

  defp parse_types(types) when is_list(types) do
    if Enum.all?(types, &(&1 in searchable_event_types())),
      do: {:ok, types},
      else: {:error, "invalid_event_type"}
  end

  defp parse_types(_), do: {:error, "invalid_event_type"}

  defp parse_optional_id(nil), do: {:ok, nil}
  defp parse_optional_id(id) when is_integer(id), do: {:ok, id}

  defp parse_optional_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> {:error, "invalid_run_id"}
    end
  end

  defp parse_optional_id(_), do: {:error, "invalid_run_id"}

  defp limit(n) when is_integer(n) and n > 0, do: min(n, @max_limit)
  defp limit(_), do: @default_limit
end
