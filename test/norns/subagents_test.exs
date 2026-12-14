defmodule Norns.SubagentsTest do
  use Norns.DataCase, async: true

  alias Norns.Subagents

  test "create_agent/1 and get_agent_by_name/2" do
    account = create_account()

    {:ok, subagent} =
      Subagents.create_subagent(%{
        account_id: account.id,
        name: "my-agent",
        system_prompt: "You help.",
        status: "idle"
      })

    assert subagent.name == "my-agent"
    assert subagent.system_prompt == "You help."
    assert Subagents.get_subagent_by_name(account.id, "my-agent").id == subagent.id
    assert Subagents.get_subagent_by_name(account.id, "nonexistent") == nil
  end

  test "agent name is unique per tenant" do
    account = create_account()

    {:ok, _} =
      Subagents.create_subagent(%{account_id: account.id, name: "dup", system_prompt: "a", status: "idle"})

    {:error, changeset} =
      Subagents.create_subagent(%{account_id: account.id, name: "dup", system_prompt: "b", status: "idle"})

    assert {"has already been taken", _} = changeset.errors[:account_id_name] || changeset.errors[:account_id]

    # But a different account can use the same name
    tenant2 = create_account()

    {:ok, agent2} =
      Subagents.create_subagent(%{account_id: tenant2.id, name: "dup", system_prompt: "c", status: "idle"})

    assert agent2.name == "dup"
  end

  describe "archive/3" do
    test "hides the agent and frees its name, keeping the row" do
      account = create_account()
      subagent = create_subagent(account, %{name: "smoke"})

      assert :ok = Subagents.archive(account.id, subagent.id)

      assert Subagents.list_subagents(account.id) == []
      assert Subagents.get_subagent_by_name(account.id, "smoke") == nil

      # By id it is still there — a run page has to name the subagent that made it.
      assert Subagents.get_subagent!(subagent.id).archived_at

      {:ok, reused} = Subagents.create_subagent(%{account_id: account.id, name: "smoke", system_prompt: "a", status: "idle"})
      assert reused.id != subagent.id
    end

    test "refuses while a run is pending, running, or waiting" do
      account = create_account()

      for status <- ["pending", "running", "waiting"] do
        subagent = create_subagent(account)
        {:ok, _} = Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: status})

        assert {:error, :active_run} = Subagents.archive(account.id, subagent.id)
        assert :ok = Subagents.archive(account.id, subagent.id, force: true)
      end
    end

    test "forcing it cancels the runs in flight, so none is left waiting" do
      account = create_account()
      subagent = create_subagent(account)
      {:ok, run} = Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "waiting"})

      assert :ok = Subagents.archive(account.id, subagent.id, force: true)

      run = Norns.Runs.get_run!(run.id)
      assert run.status == "failed"
      assert run.failure_metadata["error_code"] == "cancelled"
      assert Norns.Runs.active_runs(account.id, subagent.agent_id) == []
    end

    test "a finished run does not hold an agent open" do
      account = create_account()
      subagent = create_subagent(account)
      {:ok, _} = Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "completed"})

      assert :ok = Subagents.archive(account.id, subagent.id)
    end

    test "archiving twice, or across tenants, is not found" do
      account = create_account()
      subagent = create_subagent(account)

      assert {:error, :not_found} = Subagents.archive(create_account().id, subagent.id)
      assert :ok = Subagents.archive(account.id, subagent.id)
      assert {:error, :not_found} = Subagents.archive(account.id, subagent.id)
    end
  end
end
