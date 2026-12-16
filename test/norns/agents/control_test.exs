defmodule Norns.Agents.ControlTest do
  use Norns.DataCase, async: false

  alias Norns.{Agents, Hooks, Runs, Triggers}
  alias Norns.Agents.Control
  alias Norns.Subagents.Registry
  alias Norns.Subagents.Process, as: SubagentProcess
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

  describe "pause" do
    test "refuses new runs until resumed", %{account: account, subagent: subagent, agent: agent} do
      {:ok, agent} = Control.pause(agent)
      assert Control.paused?(agent)
      assert agent.paused_reason == "manual"

      assert Registry.send_message(account.id, subagent.id, "hello") == {:error, :agent_paused}
      assert Runs.list_runs(subagent.id) == []

      {:ok, agent} = Control.resume(agent)
      refute Control.paused?(agent)

      LLM.set_responses([done()])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      assert {:ok, _run_id} = Registry.send_message(account.id, subagent.id, "hello")
      assert await_end() == :completed
    end

    test "cancels the runs under way", %{account: account, subagent: subagent, agent: agent} do
      {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "external", status: "running"})

      {:ok, _} = Control.pause(agent)

      run = Runs.get_run!(run.id)
      assert run.status == "failed"
      assert run.failure_metadata["error_code"] == "cancelled"
    end

    test "only stops its own Agent", %{account: account, agent: agent} do
      {:ok, other} = Agents.create_agent(account.id, %{name: "Other"})
      other_sub = create_subagent(account, %{agent_id: other.id})

      {:ok, _} = Control.pause(agent)
      assert Control.paused_agent_of(other_sub.id) == nil

      LLM.set_responses([done()])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{other_sub.id}")
      assert {:ok, _} = Registry.send_message(account.id, other_sub.id, "hi")
      assert await_end() == :completed
    end

    test "a schedule trigger does not fire", %{account: account, subagent: subagent, agent: agent} do
      {:ok, trigger} =
        Triggers.create_trigger(%{account_id: account.id, subagent_id: subagent.id, name: "nightly", cron: "0 3 * * *", message: "go"})

      {:ok, _} = Control.pause(agent)
      assert Triggers.fire(trigger) == {:error, :agent_paused}
      assert Runs.list_runs(subagent.id) == []
    end

    test "a hook delivery is held and starts its run on resume", %{account: account, subagent: subagent, agent: agent} do
      {:ok, hook} = Hooks.create_hook(%{account_id: account.id, subagent_id: subagent.id, name: "inbox"})
      {:ok, agent} = Control.pause(agent)

      assert Hooks.handle_delivery(hook.token, %{"event" => "invoice.paid"}, "{}", []) == {:ok, :held}
      assert Control.held_count(agent) == 1
      assert Runs.list_runs(subagent.id) == []

      LLM.set_responses([done()])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      {:ok, agent} = Control.resume(agent)
      assert await_end() == :completed

      assert Control.held_count(agent) == 0
      [run] = Runs.list_runs(subagent.id)
      assert run.trigger_type == "webhook"
      assert run.input["user_message"] =~ "invoice.paid"
    end

    test "a spend-cap pause lifts on its own when its window ends", %{agent: agent} do
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      {:ok, agent} = Control.pause(agent, reason: "budget_exceeded", until: past)
      refute Control.paused?(agent)

      Control.resume_expired()
      assert Agents.get_agent(agent.account_id, agent.id).paused_at == nil
    end
  end

  describe "spend caps" do
    test "a run over the daily cap fails with budget_exceeded and pauses the Agent", %{account: account, subagent: subagent, agent: agent} do
      # Ten input and twenty output tokens per call on the test worker cost
      # a fraction of a cent: the first call goes through, the next is over.
      {:ok, _agent} = agent |> Agents.Agent.caps_changeset(%{daily_cap_usd: "0.00001"}) |> Repo.update()

      LLM.set_responses([done("first"), done("second")])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

      {:ok, first} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "c")
      assert await_end() == :completed
      assert Runs.get_run!(first).status == "completed"

      {:ok, second} = Registry.send_message(account.id, subagent.id, "two", conversation_key: "c")
      assert {:error, _} = await_end()

      run = Runs.get_run!(second)
      assert run.status == "failed"
      assert run.failure_metadata["error_code"] == "budget_exceeded"
      assert run.failure_metadata["error_class"] == "policy"
      assert run.failure_metadata["details"]["window"] == "daily"

      eventually(fn -> Agents.get_agent(account.id, agent.id).paused_at != nil end)
      agent = Agents.get_agent(account.id, agent.id)
      assert agent.paused_reason == "budget_exceeded"
      assert DateTime.compare(agent.paused_until, DateTime.utc_now()) == :gt
      assert Registry.send_message(account.id, subagent.id, "three") == {:error, :agent_paused}
    end

    test "usage reports spend in both windows, capped or not", %{account: account, subagent: subagent, agent: agent} do
      LLM.set_responses([done()])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      {:ok, _} = Registry.send_message(account.id, subagent.id, "one")
      assert await_end() == :completed

      assert Control.usage(agent) == []
      [hourly, daily] = Control.usage(agent, all: true)
      assert hourly.window == :hourly and daily.window == :daily
      assert Decimal.compare(hourly.spent, 0) == :gt
      assert Decimal.equal?(hourly.spent, daily.spent)
      assert Control.check_budget(account.id, agent.id) == :ok
    end

    test "caps must be positive", %{agent: agent} do
      refute Agents.Agent.caps_changeset(agent, %{hourly_cap_usd: "0"}).valid?
      assert Agents.Agent.caps_changeset(agent, %{hourly_cap_usd: "", daily_cap_usd: "5"}).valid?
    end
  end

  describe "loop guard" do
    test "a run that repeats the same tool calls fails with loop_detected", %{account: account, subagent: subagent} do
      same = %{
        content: [%{"type" => "tool_use", "id" => "call", "name" => "web_search", "input" => %{"query" => "same"}}],
        stop_reason: "tool_use"
      }

      LLM.set_responses(List.duplicate(same, 8))

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, max_steps: 20)
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      SubagentProcess.send_message(pid, "loop")
      assert {:error, _} = await_end()

      [run] = Runs.list_runs(subagent.id)
      assert run.status == "failed"
      assert run.failure_metadata["error_code"] == "loop_detected"
      assert run.failure_metadata["details"]["repeats"] == 5

      steps = run.id |> Runs.list_events() |> Enum.count(&(&1.event_type == "llm_response"))
      assert steps == 5
    end

    test "different arguments are not a loop", %{account: account, subagent: subagent} do
      responses =
        for i <- 1..6 do
          %{content: [%{"type" => "tool_use", "id" => "c#{i}", "name" => "web_search", "input" => %{"query" => "q#{i}"}}], stop_reason: "tool_use"}
        end

      LLM.set_responses(responses ++ [done()])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, max_steps: 20)
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      SubagentProcess.send_message(pid, "search")
      assert await_end() == :completed
    end
  end
end
