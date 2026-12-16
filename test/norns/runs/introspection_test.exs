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
