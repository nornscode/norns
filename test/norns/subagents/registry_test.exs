defmodule Norns.Subagents.RegistryTest do
  use Norns.DataCase, async: false

  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)

    LLM.set_responses([
      %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
    ])

    %{account: account, subagent: subagent}
  end

  describe "start_agent/3" do
    test "starts a process under DynamicSupervisor", %{account: account, subagent: subagent} do
      assert {:ok, pid} = Registry.start_subagent(subagent.id, account.id)
      assert Process.alive?(pid)
    end

    test "prevents duplicate processes for same agent", %{account: account, subagent: subagent} do
      {:ok, _pid} = Registry.start_subagent(subagent.id, account.id)
      assert {:error, {:already_started, _}} = Registry.start_subagent(subagent.id, account.id)
    end

    test "allows separate processes per conversation key", %{account: account, subagent: subagent} do
      assert {:ok, pid1} = Registry.start_subagent(subagent.id, account.id, conversation_key: "conv-1")
      assert {:ok, pid2} = Registry.start_subagent(subagent.id, account.id, conversation_key: "conv-2")
      assert pid1 != pid2
    end
  end

  describe "lookup/2" do
    test "finds running process", %{account: account, subagent: subagent} do
      {:ok, pid} = Registry.start_subagent(subagent.id, account.id)
      assert {:ok, ^pid} = Registry.lookup(account.id, subagent.id)
    end

    test "returns error for unknown agent", %{account: account} do
      assert :error = Registry.lookup(account.id, -1)
    end
  end

  describe "send_message/4" do
    test "delivers message and starts the agent if needed", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "hi back"}], stop_reason: "end_turn"}
      ])

      assert {:ok, run_id} = Registry.send_message(account.id, subagent.id, "hello")
      assert is_integer(run_id)
    end
  end

  describe "stop_agent/2" do
    test "stops a running process", %{account: account, subagent: subagent} do
      {:ok, pid} = Registry.start_subagent(subagent.id, account.id)
      assert :ok = Registry.stop_subagent(account.id, subagent.id)
      Process.sleep(50)
      refute Process.alive?(pid)
    end

    test "returns error for unknown agent", %{account: account} do
      assert {:error, :not_found} = Registry.stop_subagent(account.id, -1)
    end
  end

  describe "stop_all/2" do
    test "stops every conversation of one agent and leaves the others", %{account: account, subagent: subagent} do
      {:ok, one} = Registry.start_subagent(subagent.id, account.id, conversation_key: "one")
      {:ok, two} = Registry.start_subagent(subagent.id, account.id, conversation_key: "two")

      bystander = create_subagent(account)
      {:ok, other} = Registry.start_subagent(bystander.id, account.id)

      assert Registry.stop_all(account.id, subagent.id) == 2
      Process.sleep(50)

      refute Process.alive?(one)
      refute Process.alive?(two)
      assert Process.alive?(other)
    end

    test "an agent with nothing running stops nothing", %{account: account, subagent: subagent} do
      assert Registry.stop_all(account.id, subagent.id) == 0
    end
  end

  describe "alive?/2" do
    test "returns true for running agent", %{account: account, subagent: subagent} do
      {:ok, _pid} = Registry.start_subagent(subagent.id, account.id)
      assert Registry.alive?(account.id, subagent.id)
    end

    test "returns false for stopped agent", %{account: account, subagent: subagent} do
      refute Registry.alive?(account.id, subagent.id)
    end
  end
end
