defmodule Norns.History.Query do
  @moduledoc """
  Structured queries over one Agent's history: the `history_query` built-in.

  The model sends JSON, not SQL; this module builds the Ecto query, so the
  only things a model can ask for are the fields and filters named here, and
  scope comes from the same base query `Norns.History.search/3` uses.

      %{
        "from" => "events",
        "where" => %{"tool" => "send_email", "is_error" => true, "since" => "2026-12-01"},
        "group_by" => ["tool", "day"],
        "order" => "count",
        "limit" => 20
      }

  Without `group_by` it returns rows (events in order, or runs); with it, one
  row per group with a `count`.
  """

  import Ecto.Query

  alias Norns.{History, Repo}
  alias Norns.Runs.RunEvent

  @default_limit 20
  @max_limit 100
  @text_chars 1_000

  @group_fields %{
    "events" => ~w(event_type tool is_error outcome agent run_id conversation day),
    "runs" => ~w(status trigger outcome agent conversation day)
  }

  @where_keys %{
    "events" => ~w(agent_name conversation run_id since until text event_type tool is_error outcome from_sequence to_sequence),
    "runs" => ~w(agent_name conversation run_id since until text status trigger outcome)
  }

  # A run's newest outcome (`Norns.Runs.Outcomes`): its label and score.
  @latest_label "(SELECT o.payload ->> 'label' FROM run_events o WHERE o.run_id = ? AND o.event_type = 'outcome' ORDER BY o.sequence DESC LIMIT 1)"
  @latest_score "(SELECT (o.payload ->> 'score')::float FROM run_events o WHERE o.run_id = ? AND o.event_type = 'outcome' AND jsonb_typeof(o.payload -> 'score') = 'number' ORDER BY o.sequence DESC LIMIT 1)"

  # What a waiting run is parked on: its newest `ask_human` question.
  @pending_question "CASE WHEN ? = 'waiting' THEN (SELECT q.payload ->> 'question' FROM run_events q WHERE q.run_id = ? AND q.event_type = 'waiting_for_user' ORDER BY q.sequence DESC LIMIT 1) END"

  @doc "What `history_describe` tells the model about this tool."
  def describe do
    %{
      "tool" => "history_query",
      "from" => %{
        "events" => "one row per event: run_id, sequence, event_type, tool, is_error, outcome, score, at, agent, conversation, text",
        "runs" => "one row per run: run_id, agent, status, trigger, conversation, parent_run_id, task, output, error, question (what a waiting run asked), outcome, score, started_at, tokens"
      },
      "where" => @where_keys,
      "group_by" => @group_fields,
      "outcomes" =>
        "how a run turned out, recorded after it (label, optional score: higher is better). On runs, outcome is the newest one; where outcome takes a label, \"any\" or \"none\"",
      "order" => "newest (default), oldest, count (with group_by), or best / worst (runs, by outcome score)",
      "limit" => "default #{@default_limit}, max #{@max_limit}"
    }
  end

  @doc """
  Run a query over the history of `agents` in the account.

  Returns `{:ok, %{"rows" => [...]}}` or `{:error, reason}` with a code the
  model can act on, such as `"invalid_from"` or `"invalid_group_by: name"`.
  """
  def run(account_id, args, agents) when is_map(args) do
    with {:ok, from} <- parse_from(args["from"]),
         {:ok, where} <- parse_where(from, args["where"]),
         {:ok, group_by} <- parse_group_by(from, args["group_by"]),
         {:ok, order} <- parse_order(args["order"], group_by, from),
         {:ok, query} <- base(from, account_id, agents),
         {:ok, query} <- apply_where(query, from, where) do
      limit = limit(args["limit"])

      rows =
        if group_by == [],
          do: rows(query, from, order, limit),
          else: groups(query, from, group_by, order, limit)

      {:ok, %{"rows" => rows}}
    end
  end

  def run(_account_id, _args, _agents), do: {:error, "invalid_arguments"}

  # -- base queries: scoped runs, with named bindings for every field

  defp base("runs", account_id, agents) do
    {:ok,
     from(r in subquery(History.scoped_runs(account_id, agents)),
       as: :r,
       left_join: s in assoc(r, :subagent),
       as: :s,
       left_join: c in assoc(r, :conversation),
       as: :c
     )}
  end

  defp base("events", account_id, agents) do
    {:ok,
     from(e in RunEvent,
       as: :e,
       join: r in subquery(History.scoped_runs(account_id, agents)),
       as: :r,
       on: r.id == e.run_id,
       left_join: s in assoc(r, :subagent),
       as: :s,
       left_join: c in assoc(r, :conversation),
       as: :c,
       where: e.account_id == ^account_id
     )}
  end

  # -- filters

  defp apply_where(query, from, where) do
    Enum.reduce_while(where, {:ok, query}, fn {key, value}, {:ok, q} ->
      case filter(q, from, key, value) do
        {:ok, q} -> {:cont, {:ok, q}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp filter(q, _from, _key, nil), do: {:ok, q}
  defp filter(q, _from, "agent_name", name) when is_binary(name), do: {:ok, where(q, [s: s], s.name == ^name)}
  defp filter(q, _from, "conversation", key) when is_binary(key), do: {:ok, where(q, [c: c], c.key == ^key)}

  defp filter(q, _from, "run_id", id) do
    case int(id) do
      {:ok, id} -> {:ok, where(q, [r: r], r.id == ^id)}
      :error -> {:error, "invalid_run_id"}
    end
  end

  defp filter(q, from, key, value) when key in ["since", "until"] do
    with {:ok, %DateTime{} = t} <- History.parse_time(value) do
      {:ok, time_filter(q, from, key, t)}
    else
      _ -> {:error, "invalid_time"}
    end
  end

  defp filter(q, "events", "text", text) when is_binary(text) do
    {:ok,
     where(
       q,
       [e: e],
       fragment(
         "to_tsvector('english', norns_event_text(?, ?)) @@ websearch_to_tsquery('english', ?)",
         e.event_type,
         e.payload,
         ^text
       ) and fragment("norns_event_text(?, ?) IS NOT NULL", e.event_type, e.payload)
     )}
  end

  defp filter(q, "runs", "text", text) when is_binary(text) do
    {:ok,
     where(
       q,
       [r: r],
       fragment("to_tsvector('english', ? ->> 'user_message') @@ websearch_to_tsquery('english', ?)", r.input, ^text)
     )}
  end

  defp filter(q, "events", "event_type", type) when is_binary(type), do: {:ok, where(q, [e: e], e.event_type == ^type)}

  defp filter(q, "events", "event_type", types) when is_list(types) do
    if Enum.all?(types, &is_binary/1),
      do: {:ok, where(q, [e: e], e.event_type in ^types)},
      else: {:error, "invalid_event_type"}
  end

  defp filter(q, "events", "tool", tool) when is_binary(tool) do
    {:ok, where(q, [e: e], e.event_type in ["tool_call", "tool_result"] and fragment("? ->> 'name'", e.payload) == ^tool)}
  end

  defp filter(q, "events", "is_error", flag) when is_boolean(flag) do
    {:ok, where(q, [e: e], e.event_type == "tool_result" and fragment("(? ->> 'is_error')::boolean", e.payload) == ^flag)}
  end

  defp filter(q, "events", "outcome", label) when is_binary(label) do
    {:ok, where(q, [e: e], e.event_type == "outcome" and fragment("? ->> 'label'", e.payload) == ^label)}
  end

  defp filter(q, "runs", "outcome", "any"), do: {:ok, where(q, [r: r], not is_nil(fragment(@latest_label, r.id)))}
  defp filter(q, "runs", "outcome", "none"), do: {:ok, where(q, [r: r], is_nil(fragment(@latest_label, r.id)))}
  defp filter(q, "runs", "outcome", label) when is_binary(label), do: {:ok, where(q, [r: r], fragment(@latest_label, r.id) == ^label)}

  defp filter(q, "events", "from_sequence", n) when is_integer(n), do: {:ok, where(q, [e: e], e.sequence >= ^n)}
  defp filter(q, "events", "to_sequence", n) when is_integer(n), do: {:ok, where(q, [e: e], e.sequence <= ^n)}
  defp filter(q, "runs", "status", status) when is_binary(status), do: {:ok, where(q, [r: r], r.status == ^status)}
  defp filter(q, "runs", "trigger", trigger) when is_binary(trigger), do: {:ok, where(q, [r: r], r.trigger_type == ^trigger)}
  defp filter(_q, _from, key, _value), do: {:error, "invalid_where: #{key}"}

  defp time_filter(q, "events", "since", t), do: where(q, [e: e], e.inserted_at >= ^t)
  defp time_filter(q, "events", "until", t), do: where(q, [e: e], e.inserted_at <= ^t)
  defp time_filter(q, "runs", "since", t), do: where(q, [r: r], r.inserted_at >= ^t)
  defp time_filter(q, "runs", "until", t), do: where(q, [r: r], r.inserted_at <= ^t)

  # -- plain rows

  defp rows(query, "events", order, limit) do
    dir = if order == "oldest", do: :asc, else: :desc

    query
    |> order_by([e: e], [{^dir, e.inserted_at}, {^dir, e.sequence}])
    |> limit(^limit)
    |> select([e: e, s: s, c: c], %{
      "run_id" => e.run_id,
      "sequence" => e.sequence,
      "event_type" => e.event_type,
      "tool" => fragment("CASE WHEN ? IN ('tool_call', 'tool_result') THEN ? ->> 'name' END", e.event_type, e.payload),
      "is_error" => fragment("CASE WHEN ? = 'tool_result' THEN (? ->> 'is_error')::boolean END", e.event_type, e.payload),
      "outcome" => fragment("CASE WHEN ? = 'outcome' THEN ? ->> 'label' END", e.event_type, e.payload),
      "score" => fragment("CASE WHEN ? = 'outcome' THEN ? -> 'score' END", e.event_type, e.payload),
      "at" => e.inserted_at,
      "agent" => s.name,
      "conversation" => c.key,
      "text" => fragment("left(norns_event_text(?, ?), ?)", e.event_type, e.payload, @text_chars)
    })
    |> Repo.all()
    |> Enum.map(&compact/1)
  end

  defp rows(query, "runs", order, limit) do
    dir = if order == "oldest", do: :asc, else: :desc

    query =
      case order do
        "best" -> order_by(query, [r: r], desc_nulls_last: fragment(@latest_score, r.id), desc: r.id)
        "worst" -> order_by(query, [r: r], asc_nulls_last: fragment(@latest_score, r.id), desc: r.id)
        _ -> order_by(query, [r: r], [{^dir, r.inserted_at}, {^dir, r.id}])
      end

    query
    |> limit(^limit)
    |> select([r: r, s: s, c: c], %{
      "run_id" => r.id,
      "agent" => s.name,
      "status" => r.status,
      "trigger" => r.trigger_type,
      "conversation" => c.key,
      "task" => fragment("left(? ->> 'user_message', ?)", r.input, @text_chars),
      "output" => fragment("left(?, ?)", r.output, @text_chars),
      "error" => fragment("left(? ->> 'error', ?)", r.failure_metadata, @text_chars),
      "question" => fragment(@pending_question, r.status, r.id),
      "parent_run_id" => r.parent_run_id,
      "outcome" => fragment(@latest_label, r.id),
      "score" => fragment(@latest_score, r.id),
      "started_at" => r.inserted_at,
      "tokens" => r.input_tokens + r.output_tokens
    })
    |> Repo.all()
    |> Enum.map(&compact/1)
  end

  # -- grouped counts

  defp groups(query, from, group_by, order, limit) do
    fields = Map.new(group_by, &{&1, group_field(from, &1)})
    count = count_dynamic(from)

    query =
      query
      |> group_by(^Map.values(fields))
      |> select(^Map.put(fields, "count", count))
      |> limit(^limit)

    query =
      case order do
        "count" -> order_by(query, ^[desc: count])
        "oldest" -> order_by(query, ^Enum.map(Map.values(fields), &{:asc, &1}))
        _ -> order_by(query, ^Enum.map(Map.values(fields), &{:desc, &1}))
      end

    Repo.all(query)
  end

  defp count_dynamic("events"), do: dynamic([e: e], count(e.id))
  defp count_dynamic("runs"), do: dynamic([r: r], count(r.id))

  defp group_field("events", "event_type"), do: dynamic([e: e], e.event_type)
  defp group_field("events", "tool"), do: dynamic([e: e], fragment("? ->> 'name'", e.payload))
  defp group_field("events", "is_error"), do: dynamic([e: e], fragment("(? ->> 'is_error')::boolean", e.payload))
  defp group_field("events", "run_id"), do: dynamic([e: e], e.run_id)
  defp group_field("events", "day"), do: dynamic([e: e], fragment("to_char(?, 'YYYY-MM-DD')", e.inserted_at))
  defp group_field("events", "outcome"), do: dynamic([e: e], fragment("CASE WHEN ? = 'outcome' THEN ? ->> 'label' END", e.event_type, e.payload))
  defp group_field("runs", "outcome"), do: dynamic([r: r], fragment(@latest_label, r.id))
  defp group_field("runs", "status"), do: dynamic([r: r], r.status)
  defp group_field("runs", "trigger"), do: dynamic([r: r], r.trigger_type)
  defp group_field("runs", "day"), do: dynamic([r: r], fragment("to_char(?, 'YYYY-MM-DD')", r.inserted_at))
  defp group_field(_from, "agent"), do: dynamic([s: s], s.name)
  defp group_field(_from, "conversation"), do: dynamic([c: c], c.key)

  # -- argument parsing

  defp parse_from(from) when from in ["events", "runs"], do: {:ok, from}
  defp parse_from(_), do: {:error, "invalid_from: use events or runs"}

  defp parse_where(_from, nil), do: {:ok, %{}}

  defp parse_where(from, where) when is_map(where) do
    case Enum.find(Map.keys(where), &(&1 not in @where_keys[from])) do
      nil -> {:ok, where}
      key -> {:error, "invalid_where: #{key}"}
    end
  end

  defp parse_where(_from, _), do: {:error, "invalid_where"}

  defp parse_group_by(_from, nil), do: {:ok, []}
  defp parse_group_by(from, field) when is_binary(field), do: parse_group_by(from, [field])

  defp parse_group_by(from, fields) when is_list(fields) do
    case Enum.find(fields, &(&1 not in @group_fields[from])) do
      nil -> {:ok, Enum.uniq(fields)}
      field -> {:error, "invalid_group_by: #{inspect(field)}"}
    end
  end

  defp parse_group_by(_from, _), do: {:error, "invalid_group_by"}

  defp parse_order(nil, [], _from), do: {:ok, "newest"}
  defp parse_order(nil, _group_by, _from), do: {:ok, "count"}
  defp parse_order(order, _group_by, _from) when order in ["newest", "oldest"], do: {:ok, order}
  defp parse_order(order, [], "runs") when order in ["best", "worst"], do: {:ok, order}
  defp parse_order("count", [_ | _], _from), do: {:ok, "count"}
  defp parse_order(_, _, _), do: {:error, "invalid_order"}

  defp limit(n) when is_integer(n) and n > 0, do: min(n, @max_limit)
  defp limit(_), do: @default_limit

  defp int(n) when is_integer(n), do: {:ok, n}

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp int(_), do: :error

  defp compact(row), do: Map.reject(row, fn {_k, v} -> is_nil(v) end)
end
