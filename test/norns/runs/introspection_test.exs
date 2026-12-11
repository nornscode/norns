defmodule Norns.Runs.IntrospectionTest do
  use Norns.DataCase, async: true

  alias Norns.Runs
  alias Norns.Runs.Introspection

  setup do
    account = create_account()
    subagent = create_subagent(account, %{name: "watched-agent"})
    %{account: account, subagent: subagent}
  end

  defp run(account, subagent, attrs) do
    {:ok, run} =
      Runs.create_run(
        Map.merge(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "message", status: "running"}, attrs)
      )

    run
  end

  describe "list_runs/2" do
    test "lists the tenant's runs with agent, task and outcome", %{account: account, subagent: subagent} do
      run(account, subagent, %{status: "completed", input: %{"user_message" => "sum the numbers"}, output: "42"})
      run(account, subagent, %{status: "failed", failure_metadata: %{"error" => "worker gone"}})

      {:ok, runs} = Introspection.list_runs(account.id, %{})

      assert length(runs) == 2
      completed = Enum.find(runs, &(&1["status"] == "completed"))
      assert completed["agent"] == "watched-agent"
      assert completed["task"] == "sum the numbers"
      assert completed["output"] == "42"

      failed = Enum.find(runs, &(&1["status"] == "failed"))
      assert failed["output"] == "error: worker gone"
    end

    test "filters by agent name and status", %{account: account, subagent: subagent} do
      other = create_subagent(account, %{name: "other-agent"})
      run(account, subagent, %{status: "completed"})
      run(account, other, %{status: "completed"})
      run(account, other, %{status: "running"})

      {:ok, runs} = Introspection.list_runs(account.id, %{"agent_name" => "other-agent", "status" => "completed"})

      assert [%{"agent" => "other-agent", "status" => "completed"}] = runs
    end

    test "shows the question a waiting run is parked on", %{account: account, subagent: subagent} do
      waiting = run(account, subagent, %{status: "waiting"})

      {:ok, _} =
        Runs.append_event(waiting, %{
          event_type: "waiting_for_user",
          payload: %{"question" => "ship it?", "tool_call_id" => "c1", "step" => 1}
        })

      {:ok, [entry]} = Introspection.list_runs(account.id, %{"status" => "waiting"})
      assert entry["pending_question"] == "ship it?"
    end

    test "does not see other tenants", %{account: account} do
      other_account = create_account()
      run(other_account, create_subagent(other_account), %{})

      assert {:ok, []} = Introspection.list_runs(account.id, %{})
    end

    test "truncates long tasks", %{account: account, subagent: subagent} do
      run(account, subagent, %{input: %{"user_message" => String.duplicate("a", 500)}})

      {:ok, [entry]} = Introspection.list_runs(account.id, %{})
      assert entry["task"] =~ "(truncated)"
      assert String.length(entry["task"]) < 250
    end

    test "rejects an unknown agent or status", %{account: account} do
      assert {:error, "unknown_agent"} = Introspection.list_runs(account.id, %{"agent_name" => "nobody"})
      assert {:error, "invalid_status"} = Introspection.list_runs(account.id, %{"status" => "exploded"})
    end
  end

  describe "inspect_run/2" do
    test "returns the trace summary with task and outcome", %{account: account, subagent: subagent} do
      r = run(account, subagent, %{status: "completed", input: %{"user_message" => "do the thing"}, output: "done"})

      {:ok, summary} = Introspection.inspect_run(account.id, r.id)

      assert summary.run_id == r.id
      assert summary.verdict == "completed"
      assert summary.task == "do the thing"
      assert summary.output == "done"
      assert summary.pending_question == nil
    end

    test "accepts a string id", %{account: account, subagent: subagent} do
      r = run(account, subagent, %{})
      assert {:ok, %{run_id: id}} = Introspection.inspect_run(account.id, to_string(r.id))
      assert id == r.id
    end

    test "reports another tenant's run as not found", %{account: account} do
      other_account = create_account()
      foreign = run(other_account, create_subagent(other_account), %{})

      assert {:error, "run_not_found"} = Introspection.inspect_run(account.id, foreign.id)
      assert {:error, "run_not_found"} = Introspection.inspect_run(account.id, -1)
      assert {:error, "run_not_found"} = Introspection.inspect_run(account.id, "abc")
    end
  end
end
