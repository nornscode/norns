defmodule NornsWeb.RunController do
  use NornsWeb, :controller

  alias Norns.Runs
  alias Norns.Subagents.Registry

  @statuses ["pending", "running", "waiting", "completed", "failed", "superseded"]

  def index(conn, params) do
    account = conn.assigns.current_account
    limit = params["limit"] && String.to_integer(params["limit"]) || 50

    with {:ok, status} <- parse_status(params["status"]),
         {:ok, subagent_id} <- parse_subagent_id(params["subagent_id"]),
         {:ok, group_id} <- parse_group_id(params["group_id"]),
         {:ok, scope} <- NornsWeb.AgentScope.narrowed(conn, params) do
      runs =
        Runs.list_runs_for_account(account.id,
          limit: limit,
          status: status,
          subagent_id: subagent_id,
          group_id: group_id,
          outcome: parse_outcome(params["outcome"]),
          agents: scope
        )
      json(conn, %{data: Enum.map(runs, &NornsWeb.JSON.run/1)})
    else
      {:error, message} -> conn |> put_status(422) |> json(%{error: message})
    end
  end

  defp parse_status(nil), do: {:ok, nil}
  defp parse_status(status) when status in @statuses, do: {:ok, status}
  defp parse_status(_), do: {:error, "status must be one of: #{Enum.join(@statuses, ", ")}"}

  # `?outcome=good` (the run's newest outcome is labelled good), `?outcome=any`
  # (it has one), `?outcome=none` (it has none).
  defp parse_outcome(nil), do: nil
  defp parse_outcome(""), do: nil
  defp parse_outcome("any"), do: :any
  defp parse_outcome("none"), do: :none
  defp parse_outcome(label) when is_binary(label), do: label
  defp parse_outcome(_), do: nil

  defp parse_group_id(nil), do: {:ok, nil}

  defp parse_group_id(id) do
    case Integer.parse(to_string(id)) do
      {parsed, ""} -> {:ok, parsed}
      _ -> {:error, "group_id must be an integer"}
    end
  end

  defp parse_subagent_id(nil), do: {:ok, nil}

  defp parse_subagent_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {parsed, ""} -> {:ok, parsed}
      _ -> {:error, "subagent_id must be an integer"}
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, run} <- fetch_run(conn, id) do
      json(conn, %{data: NornsWeb.JSON.run(run)})
    end
  end

  def retry(conn, %{"id" => id}) do
    account = conn.assigns.current_account

    with {:ok, run} <- fetch_run(conn, id) do
      message = get_in(run.input, ["user_message"])

      cond do
        run.status not in ["failed", "completed"] ->
          conn |> put_status(409) |> json(%{error: "run is still in progress"})

        is_nil(message) ->
          conn |> put_status(422) |> json(%{error: "run has no user_message to retry"})

        true ->
          case Registry.send_message(account.id, run.subagent_id, message, origin: %{"kind" => "retry", "run_id" => run.id}) do
            {:ok, run_id} ->
              conn |> put_status(202) |> json(%{status: "accepted", run_id: run_id})

            {:error, :busy} ->
              conn |> put_status(409) |> json(%{error: "agent is busy"})

            {:error, :indeterminate} ->
              conn |> put_status(503) |> json(%{error: "indeterminate", message: "the process stopped while taking the message; it may have been accepted. Check the conversation's runs before sending again"})

            {:error, :agent_paused} ->
              conn |> put_status(409) |> json(%{error: "agent_paused", message: "its Agent is paused"})

            {:error, :not_found} = not_found ->
              not_found

            {:error, reason} ->
              conn |> put_status(500) |> json(%{error: inspect(reason)})
          end
      end
    end
  end

  @doc """
  Answer the question a run is parked on. `answer` is required.

  `question_id` (the run's `waiting_for.question_id`, or its `run.waiting`
  webhook's) names the question. `tool_call_id` names it too, but only
  while no other question in the run had that id: some providers number
  calls per response, so a later question can reuse it. Either may be left
  out only while the open question is the only one the run has asked. A
  value that is present must be a non-empty string; `null` counts as left
  out. Every refusal changes nothing:

    * 422 `{"error": "answer is required"}`, or `{"error":
      "question_id must be a string"}` (or `tool_call_id`).
    * 409 `{"error": "run is not waiting for input"}` — this run is not the
      one waiting (it finished, or its conversation moved on).
    * 409 `{"error": "agent is not running"}`.
    * 409 `{"error": "stale_question", "message", "waiting_for"}` — the
      named question is not the open one.
    * 409 `{"error": "question_required", "message", "waiting_for"}` — no
      question named, or a reused `tool_call_id`, and the run has asked
      more than one.

  `waiting_for` is the open question (`question`, `tool_call_id`,
  `question_id`, `asked_at`) as the process that refused held it. Accepted:
  202 `{"status": "accepted", "run_id", "tool_call_id", "question_id"}`, the
  question answered.
  """
  def reply(conn, %{"id" => id} = params) do
    account = conn.assigns.current_account
    answer = params["answer"]
    refs = Map.take(params, ["question_id", "tool_call_id"]) |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    with {:ok, run} <- fetch_run(conn, id) do
      cond do
        is_nil(answer) or not is_binary(answer) ->
          conn |> put_status(422) |> json(%{error: "answer is required"})

        bad = Enum.find(refs, fn {_k, v} -> not (is_binary(v) and v != "") end) ->
          conn |> put_status(422) |> json(%{error: "#{elem(bad, 0)} must be a string"})

        true ->
          opts = Enum.map(refs, fn {k, v} -> {String.to_existing_atom(k), v} end)

          case Registry.answer_question(account.id, run, answer, opts) do
            {:ok, answered} ->
              conn
              |> put_status(202)
              |> json(%{status: "accepted", run_id: run.id, tool_call_id: answered["tool_call_id"], question_id: answered["question_id"]})

            {:error, {:stale_question, open}} ->
              question_conflict(conn, open, "stale_question", "that question is no longer open")

            {:error, {:question_required, open}} ->
              question_conflict(
                conn,
                open,
                "question_required",
                "this run has asked more than one question; send the open question's question_id"
              )

            {:error, {:invalid_question_id, key}} ->
              conn |> put_status(422) |> json(%{error: "#{key} must be a string"})

            {:error, :not_waiting} ->
              conn |> put_status(409) |> json(%{error: "run is not waiting for input"})

            {:error, :not_running} ->
              conn |> put_status(409) |> json(%{error: "agent is not running"})

            {:error, reason} ->
              conn |> put_status(500) |> json(%{error: inspect(reason)})
          end
      end
    end
  end

  # `open` is what the refusing process held: rereading the run here could
  # find it finished (no question) or already parked on a newer one.
  defp question_conflict(conn, open, error, message) do
    conn |> put_status(409) |> json(%{error: error, message: message, waiting_for: open})
  end

  @doc """
  Stop a run under way. It fails with error code `cancelled`; the subagent's
  conversation stays and takes the next message. Idempotent in effect: a
  run that already ended answers 409.
  """
  def cancel(conn, %{"id" => id}) do
    with {:ok, run} <- fetch_run(conn, id) do
      case Norns.Runs.Cancel.cancel(run) do
        {:ok, run} ->
          json(conn, %{status: "cancelled", run_id: run.id, data: NornsWeb.JSON.run(run)})

        {:error, :finished} ->
          conn |> put_status(409) |> json(%{error: "run has already finished"})

        {:error, reason} ->
          conn |> put_status(500) |> json(%{error: inspect(reason)})
      end
    end
  end

  @doc """
  Fork a run from a step: a new run on the parent's history up to that step,
  in a fresh conversation, optionally with a new user message and a
  system_prompt or model override (which creates a variant subagent).
  """
  def fork(conn, %{"id" => id} = params) do
    with {:ok, run} <- fetch_run(conn, id) do
      opts = [
        step: Map.get(params, "step"),
        message: Map.get(params, "message"),
        system_prompt: Map.get(params, "system_prompt"),
        model: Map.get(params, "model")
      ]

      case Norns.Runs.Fork.fork(run, opts) do
        {:ok, %{run: forked, subagent: subagent}} ->
          conn |> put_status(201) |> json(%{status: "accepted", run_id: forked.id, subagent_id: subagent.id, data: NornsWeb.JSON.run(forked)})

        {:error, {:invalid, message}} ->
          conn |> put_status(422) |> json(%{error: message})

        {:error, :not_found} ->
          conn |> put_status(404) |> json(%{error: "not found"})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn |> put_status(422) |> json(%{error: inspect(changeset.errors)})

        {:error, reason} when reason in [:paused, :archived] ->
          conn |> put_status(409) |> json(%{error: "agent_#{reason}"})

        {:error, reason} ->
          conn |> put_status(500) |> json(%{error: inspect(reason)})
      end
    end
  end

  @doc "A run's outcomes, oldest first."
  def outcomes(conn, %{"id" => id}) do
    with {:ok, run} <- fetch_run(conn, id) do
      json(conn, %{data: Enum.map(Norns.Runs.Outcomes.list(run.id), &NornsWeb.JSON.outcome/1)})
    end
  end

  @doc """
  Record how a run turned out: `label` (required), `score` (a number,
  higher is better), `text`, and `key` (an outcome with a key the run
  already has is not recorded twice). Any time after the run, from a
  person, a worker, or another agent's tool.
  """
  def record_outcome(conn, %{"id" => id} = params) do
    with {:ok, run} <- fetch_run(conn, id) do
      attrs =
        params
        |> Map.take(["label", "score", "text", "key"])
        |> Map.put("by", %{"kind" => "api", "key" => conn.assigns[:api_key_name]})

      case Norns.Runs.Outcomes.record(run, attrs) do
        {:ok, event} ->
          conn |> put_status(201) |> json(%{data: NornsWeb.JSON.outcome(event)})

        {:error, message} ->
          conn |> put_status(422) |> json(%{error: message})
      end
    end
  end

  def events(conn, %{"id" => id}) do
    with {:ok, _run} <- fetch_run(conn, id) do
      events = Runs.list_events(String.to_integer(id))
      json(conn, %{data: Enum.map(events, &NornsWeb.JSON.run_event/1)})
    end
  end

  @doc """
  A fixed-size account of what the run did.

  Use this rather than `events` when something needs to reason about a run:
  the event log carries full message arrays and runs to megabytes, while this
  stays a few kilobytes however long the run was. Elided detail comes with the
  sequence range to fetch it from `events`.
  """
  def summary(conn, %{"id" => id}) do
    with {:ok, run} <- fetch_run(conn, id),
         {:ok, summary} <- Runs.trace_summary(run.id) do
      json(conn, %{data: summary})
    end
  end

  defp fetch_run(conn, id) do
    Runs.fetch_run(conn.assigns.current_account.id, id, NornsWeb.AgentScope.agents(conn))
  end

  def action(conn, _) do
    case apply(__MODULE__, action_name(conn), [conn, conn.params]) do
      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "not found"})

      conn ->
        conn
    end
  end
end
