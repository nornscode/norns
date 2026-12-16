defmodule Norns.History.QueryTest do
  use Norns.DataCase, async: true

  alias Norns.{Agents, Runs}
  alias Norns.History.Query

  setup do
    account = create_account()
    subagent = create_subagent(account, %{name: "steward"})
    {:ok, other_agent} = Agents.create_agent(account.id, %{name: "other", slug: "other"})
    outsider = create_subagent(account, %{name: "outsider", agent_id: other_agent.id})

    r1 = run(account, subagent, %{status: "completed", input: %{"user_message" => "email Bob about the invoice"}})
    r2 = run(account, subagent, %{status: "failed", failure_metadata: %{"error" => "smtp down"}})
    o = run(account, outsider, %{status: "completed"})

    for {r, ok?} <- [{r1, true}, {r2, false}, {r2, false}, {o, false}] do
      call(r, "send_email", ok?)
    end

    %{account: account, scope: [subagent.agent_id], r1: r1, r2: r2}
  end

  defp run(account, subagent, attrs) do
    {:ok, run} = Runs.create_run(Map.merge(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "message"}, attrs))
    run
  end

  defp call(run, tool, ok?) do
    id = "c#{System.unique_integer([:positive])}"

    {:ok, _} =
      Runs.append_event(run, %{
        event_type: "tool_call",
        payload: %{"name" => tool, "arguments" => %{"to" => "bob"}, "tool_call_id" => id, "step" => 1}
      })

    {:ok, _} =
      Runs.append_event(run, %{
        event_type: "tool_result",
        payload: %{
          "name" => tool,
          "content" => if(ok?, do: "sent", else: "smtp error"),
          "is_error" => not ok?,
          "tool_call_id" => id,
          "step" => 1
        }
      })
  end

  test "counts failing tool results, within the Agent only", %{account: account, scope: scope} do
    assert {:ok, %{"rows" => rows}} =
             Query.run(
               account.id,
               %{"from" => "events", "where" => %{"event_type" => "tool_result"}, "group_by" => ["tool", "is_error"]},
               scope
             )

    assert rows == [
             %{"tool" => "send_email", "is_error" => true, "count" => 2},
             %{"tool" => "send_email", "is_error" => false, "count" => 1}
           ]
  end

  test "filters events and returns rows in order", %{account: account, scope: scope, r2: r2} do
    {:ok, %{"rows" => rows}} =
      Query.run(account.id, %{"from" => "events", "where" => %{"run_id" => r2.id}, "order" => "oldest"}, scope)

    sequences = Enum.map(rows, & &1["sequence"])
    assert sequences == Enum.sort(sequences)
    assert length(rows) == 4
    assert Enum.all?(rows, &(&1["agent"] == "steward"))

    {:ok, %{"rows" => errors}} =
      Query.run(account.id, %{"from" => "events", "where" => %{"tool" => "send_email", "is_error" => true}}, scope)

    assert length(errors) == 2
    assert Enum.all?(errors, &(&1["text"] =~ "smtp error"))
  end

  test "queries runs by status and text", %{account: account, scope: scope, r1: r1} do
    assert {:ok, %{"rows" => [%{"run_id" => id, "task" => "email Bob about the invoice"}]}} =
             Query.run(account.id, %{"from" => "runs", "where" => %{"text" => "invoice"}}, scope)

    assert id == r1.id

    assert {:ok, %{"rows" => [%{"error" => "smtp down", "status" => "failed"}]}} =
             Query.run(account.id, %{"from" => "runs", "where" => %{"status" => "failed"}}, scope)

    assert {:ok, %{"rows" => rows}} = Query.run(account.id, %{"from" => "runs", "group_by" => ["status", "day"]}, scope)
    assert Enum.sort(Enum.map(rows, & &1["status"])) == ["completed", "failed"]
    assert Enum.all?(rows, &(&1["day"] =~ ~r/^\d{4}-\d{2}-\d{2}$/))
  end

  test "a waiting run's row carries its question and its parent", %{account: account, scope: scope, r1: r1} do
    subagent = Norns.Subagents.get_subagent_by_name(account.id, "steward", scope)
    waiting = run(account, subagent, %{status: "waiting", parent_run_id: r1.id})

    {:ok, _} =
      Runs.append_event(waiting, %{
        event_type: "waiting_for_user",
        payload: %{"question" => "ship it?", "tool_call_id" => "q1", "step" => 1}
      })

    assert {:ok, %{"rows" => [row]}} =
             Query.run(account.id, %{"from" => "runs", "where" => %{"status" => "waiting"}}, scope)

    assert row["run_id"] == waiting.id
    assert row["question"] == "ship it?"
    assert row["parent_run_id"] == r1.id

    {:ok, %{"rows" => rows}} = Query.run(account.id, %{"from" => "runs", "where" => %{"status" => "completed"}}, scope)
    refute Enum.any?(rows, &Map.has_key?(&1, "question"))
  end

  test "never sees another account", %{scope: scope} do
    other = create_account()
    assert {:ok, %{"rows" => []}} = Query.run(other.id, %{"from" => "events"}, scope)
  end

  test "rejects unknown fields", %{account: account, scope: scope} do
    assert {:error, "invalid_from" <> _} = Query.run(account.id, %{"from" => "accounts"}, scope)
    assert {:error, "invalid_where: payload"} = Query.run(account.id, %{"from" => "events", "where" => %{"payload" => "x"}}, scope)
    assert {:error, "invalid_where: status"} = Query.run(account.id, %{"from" => "events", "where" => %{"status" => "failed"}}, scope)
    assert {:error, "invalid_group_by" <> _} = Query.run(account.id, %{"from" => "runs", "group_by" => ["tool"]}, scope)
    assert {:error, "invalid_order"} = Query.run(account.id, %{"from" => "runs", "order" => "count"}, scope)
    assert {:error, "invalid_time"} = Query.run(account.id, %{"from" => "runs", "where" => %{"since" => "yesterday"}}, scope)
  end
end
