defmodule Norns.Runs.GroupsTest do
  use Norns.DataCase, async: false

  alias Norns.{Agents, Runs}
  alias Norns.Runs.Groups
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)
    agent = Agents.default_agent!(account.id)
    %{account: account, subagent: subagent, agent: agent}
  end

  defp done(text \\ "done"), do: %{content: [%{"type" => "text", "text" => text}], stop_reason: "end_turn"}

  defp await_end do
    receive do
      {:completed, _} -> :completed
      {:error, payload} -> {:error, payload}
    after
      5000 -> flunk("run did not end")
    end
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  test "a run started in a group joins it, and a child of it joins too", %{account: account, subagent: subagent, agent: agent} do
    {:ok, group} = Groups.create_group(agent, %{name: "batch"})

    LLM.set_responses([done()])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", group_id: group.id)
    assert await_end() == :completed
    assert Runs.get_run!(run_id).group_id == group.id

    {:ok, child} =
      Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "launch", status: "pending", parent_run_id: run_id})

    assert child.group_id == group.id
    assert Groups.counts(group) == %{"completed" => 1, "pending" => 1}
    assert Enum.map(Groups.runs(group), & &1.id) |> Enum.sort() == Enum.sort([run_id, child.id])
  end

  test "a group that is not open refuses new runs", %{account: account, subagent: subagent, agent: agent} do
    {:ok, group} = Groups.create_group(agent, %{})
    {:ok, _} = Groups.close(group)

    assert Registry.send_message(account.id, subagent.id, "go", group_id: group.id) == {:error, :group_closed}
    assert Runs.list_runs(subagent.id) == []
  end

  test "cancel stops taking runs and cancels the runs under way", %{account: account, subagent: subagent, agent: agent} do
    {:ok, group} = Groups.create_group(agent, %{})

    {:ok, run} =
      Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "external", status: "running", group_id: group.id})

    {:ok, group} = Groups.cancel(group)
    assert group.status == "cancelled"

    run = Runs.get_run!(run.id)
    assert run.status == "failed"
    assert run.failure_metadata["error_code"] == "cancelled"
  end

  test "a run over the group's budget fails and the group stops taking runs", %{account: account, subagent: subagent, agent: agent} do
    # The test worker's usage costs a fraction of a cent: the first call goes
    # through, the next is over.
    {:ok, group} = Groups.create_group(agent, %{budget_usd: "0.00001"})

    LLM.set_responses([done("first"), done("second")])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    {:ok, first} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "c", group_id: group.id)
    assert await_end() == :completed
    assert Runs.get_run!(first).status == "completed"

    {:ok, second} = Registry.send_message(account.id, subagent.id, "two", conversation_key: "c", group_id: group.id)
    assert {:error, _} = await_end()

    run = Runs.get_run!(second)
    assert run.status == "failed"
    assert run.failure_metadata["error_code"] == "budget_exceeded"
    assert run.failure_metadata["details"]["group_id"] == group.id

    eventually(fn -> Groups.get_group(account.id, group.id).status == "over_budget" end)
    assert Registry.send_message(account.id, subagent.id, "three", group_id: group.id) == {:error, :group_closed}

    # The Agent itself is not paused: other work goes on.
    assert Agents.get_agent(account.id, agent.id).paused_at == nil

    # Raising the budget reopens the group.
    {:ok, group} = Groups.update_group(Groups.get_group(account.id, group.id), %{budget_usd: "100"})
    assert group.status == "open"
  end

  test "a run outside any group is not checked against groups", %{account: account, subagent: subagent} do
    LLM.set_responses([done()])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go")
    assert await_end() == :completed
    assert Runs.get_run!(run_id).group_id == nil
  end
end
