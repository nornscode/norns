defmodule Norns.Subagents.ProcessAskAgentTest do
  @moduledoc """
  `ask_agent`: one Agent asking another at a door, through a grant.
  """

  use Norns.DataCase, async: false

  alias Norns.Agents
  alias Norns.Agents.{Definition, Grants}
  alias Norns.Runs
  alias Norns.Runs.Run
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    n = System.unique_integer([:positive])

    {:ok, family} = Agents.create_agent(account.id, %{name: "Family", slug: "family-#{n}"})
    {:ok, sam} = Agents.create_agent(account.id, %{name: "Sam", slug: "sam-#{n}"})

    {:ok, _} =
      Definition.push(account.id, family, %{
        "subagents" => [
          %{"name" => "manager-#{n}", "system_prompt" => "Coordinate.", "model_config" => %{"tools" => %{"builtins" => ["ask_agent"]}}},
          %{"name" => "plain-#{n}", "system_prompt" => "No asking."}
        ]
      })

    {:ok, _} =
      Definition.push(account.id, sam, %{
        "subagents" => [
          %{"name" => "sam-main-#{n}", "system_prompt" => "Sam's agent."},
          %{"name" => "sam-family-#{n}", "system_prompt" => "Answer the family."},
          %{"name" => "sam-work-#{n}", "system_prompt" => "Answer work."}
        ],
        "doors" => [
          %{"name" => "family", "subagent" => "sam-family-#{n}"},
          %{"name" => "work", "subagent" => "sam-work-#{n}"}
        ]
      })

    manager = Norns.Subagents.get_subagent_by_name(account.id, "manager-#{n}")
    plain = Norns.Subagents.get_subagent_by_name(account.id, "plain-#{n}")
    door = Norns.Subagents.get_subagent_by_name(account.id, "sam-family-#{n}")

    %{account: account, family: family, sam: sam, manager: manager, plain: plain, door: door}
  end

  defp ask(input, id \\ "call_ask") do
    %{content: [%{"type" => "tool_use", "id" => id, "name" => "ask_agent", "input" => input}], stop_reason: "tool_use"}
  end

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  defp ask_human(q) do
    %{content: [%{"type" => "tool_use", "id" => "call_human", "name" => "ask_human", "input" => %{"question" => q}}], stop_reason: "tool_use"}
  end

  defp start(subagent, account, message) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    SubagentProcess.send_message(pid, message)
    pid
  end

  defp ask_result(run_id) do
    run_id
    |> Runs.list_events()
    |> Enum.find(&(&1.event_type == "tool_result" && &1.payload["name"] == "ask_agent"))
  end

  defp runs_of(subagent), do: Repo.all(from r in Run, where: r.subagent_id == ^subagent.id, order_by: r.id)

  test "a granted ask starts a run at the door and returns its answer", ctx do
    %{account: account, family: family, sam: sam, manager: manager, door: door} = ctx
    {:ok, _} = Grants.create(sam, family.slug, "family")

    LLM.set_responses([
      ask(%{"agent" => sam.slug, "message" => "When is Alex's birthday?"}),
      text("March 3."),
      text("Alex's birthday is March 3.")
    ])

    pid = start(manager, account, "check birthdays")
    manager_id = manager.id
    assert_receive {:completed, %{subagent_id: ^manager_id}}, 5000

    parent_run_id = SubagentProcess.get_state(pid).run_id
    result = ask_result(parent_run_id)

    assert result.payload["kind"] == "ask_answered"
    assert result.payload["is_error"] == false
    assert result.payload["content"] == "March 3."
    assert %{"agent" => agent, "door" => "family", "run_id" => child_id} = result.payload["data"]
    assert agent == sam.slug

    [child] = runs_of(door)
    assert child.id == child_id
    assert child.parent_run_id == parent_run_id
    assert child.agent_id == sam.id
    assert child.origin["kind"] == "ask"
    assert child.origin["agent"] == family.slug

    # The door knows who is asking, from core, not from the message.
    assert child.caller["kind"] == "agent"
    assert child.caller["via"] == "ask"
    assert child.caller["agent"] == family.slug
    assert child.caller["door"] == "family"
    assert child.caller["id"] == "subagent:#{manager.id}"

    request = Enum.find(Runs.list_events(parent_run_id), &(&1.event_type == "llm_request"))
    assert "ask_agent" in request.payload["tools"]

    launched = Enum.find(Runs.list_events(parent_run_id), &(&1.event_type == "subagent_launched"))
    assert launched.payload["tool"] == "ask_agent"
    assert {:ok, _, _} = DateTime.from_iso8601(launched.payload["deadline_at"])
  end

  test "without a grant nothing reaches the target", ctx do
    %{account: account, sam: sam, manager: manager, door: door} = ctx

    LLM.set_responses([ask(%{"agent" => sam.slug, "door" => "family", "message" => "hi"}), text("ok")])
    pid = start(manager, account, "go")
    assert_receive {:completed, _}, 5000

    run_id = SubagentProcess.get_state(pid).run_id
    result = ask_result(run_id)
    assert result.payload["kind"] == "ask_no_grant"
    assert result.payload["is_error"]
    assert runs_of(door) == []

    denied = Enum.find(Runs.list_events(run_id), &(&1.event_type == "ask_agent_denied"))
    assert denied.payload["reason"] == "no_grant"
  end

  test "an unknown agent reads the same as no grant", ctx do
    LLM.set_responses([ask(%{"agent" => "nobody-here", "message" => "hi"}), text("ok")])
    pid = start(ctx.manager, ctx.account, "go")
    assert_receive {:completed, _}, 5000
    assert ask_result(SubagentProcess.get_state(pid).run_id).payload["kind"] == "ask_no_grant"
  end

  test "an expired grant is no grant", ctx do
    %{account: account, family: family, sam: sam, manager: manager} = ctx
    {:ok, _} = Grants.create(sam, family.slug, "family", %{expires_at: DateTime.add(DateTime.utc_now(), -60)})

    LLM.set_responses([ask(%{"agent" => sam.slug, "message" => "hi"}), text("ok")])
    pid = start(manager, account, "go")
    assert_receive {:completed, _}, 5000
    assert ask_result(SubagentProcess.get_state(pid).run_id).payload["kind"] == "ask_no_grant"
  end

  test "two granted doors and none named asks the model to pick", ctx do
    %{account: account, family: family, sam: sam, manager: manager} = ctx
    {:ok, _} = Grants.create(sam, family.slug, "family")
    {:ok, _} = Grants.create(sam, family.slug, "work")

    LLM.set_responses([ask(%{"agent" => sam.slug, "message" => "hi"}), text("ok")])
    pid = start(manager, account, "go")
    assert_receive {:completed, _}, 5000

    result = ask_result(SubagentProcess.get_state(pid).run_id)
    assert result.payload["kind"] == "ask_door_required"
    assert result.payload["data"]["doors"] == ["family", "work"]
  end

  test "ask_agent is opt-in: a subagent that doesn't name it can't call it", ctx do
    %{account: account, family: family, sam: sam, plain: plain, door: door} = ctx
    {:ok, _} = Grants.create(sam, family.slug, "family")

    LLM.set_responses([ask(%{"agent" => sam.slug, "message" => "hi"}), text("ok")])
    pid = start(plain, account, "go")
    assert_receive {:completed, _}, 5000

    events = Runs.list_events(SubagentProcess.get_state(pid).run_id)
    denial = Enum.find(events, &(&1.event_type == "tool_call_denied"))
    assert denial.payload["tool_name"] == "ask_agent"
    assert denial.payload["reason"] == "builtin_withheld"
    assert runs_of(door) == []

    # Nor is it offered.
    request = Enum.find(events, &(&1.event_type == "llm_request"))
    refute "ask_agent" in request.payload["tools"]
  end

  test "the door's run cancelled (its owner said no) is a decline", ctx do
    %{account: account, family: family, sam: sam, manager: manager, door: door} = ctx
    {:ok, _} = Grants.create(sam, family.slug, "family")

    LLM.set_responses([
      ask(%{"agent" => sam.slug, "message" => "Share your calendar?"}),
      ask_human("The family manager asks for your calendar. Share?"),
      text("They declined.")
    ])

    door_id = door.id
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{door_id}")
    pid = start(manager, account, "go")
    assert_receive {:waiting_for_user, %{subagent_id: ^door_id}}, 5000

    [child] = runs_of(door)
    {:ok, _} = Norns.Runs.Cancel.cancel(child)

    manager_id = manager.id
    assert_receive {:completed, %{subagent_id: ^manager_id}}, 5000

    result = ask_result(SubagentProcess.get_state(pid).run_id)
    assert result.payload["kind"] == "ask_declined"
    assert result.payload["is_error"] == false
  end

  test "past the deadline the parent hears timed_out and the door's run stops", ctx do
    %{account: account, family: family, sam: sam, manager: manager, door: door} = ctx
    {:ok, _} = Grants.create(sam, family.slug, "family")

    LLM.set_responses([
      ask(%{"agent" => sam.slug, "message" => "Pick up Alex?", "deadline_minutes" => 30}),
      ask_human("Can you pick up Alex at 3?"),
      text("No answer in time.")
    ])

    door_id = door.id
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{door_id}")
    pid = start(manager, account, "go")
    assert_receive {:waiting_for_user, %{subagent_id: ^door_id}}, 5000

    [child] = runs_of(door)
    send(pid, {:ask_deadline, child.id})

    manager_id = manager.id
    assert_receive {:completed, %{subagent_id: ^manager_id}}, 5000

    result = ask_result(SubagentProcess.get_state(pid).run_id)
    assert result.payload["kind"] == "ask_timed_out"
    assert Runs.get_run!(child.id).status == "failed"
  end

  test "a paused target fails the ask without starting anything", ctx do
    %{account: account, family: family, sam: sam, manager: manager, door: door} = ctx
    {:ok, _} = Grants.create(sam, family.slug, "family")
    {:ok, _} = Norns.Agents.Control.pause(sam)

    LLM.set_responses([ask(%{"agent" => sam.slug, "message" => "hi"}), text("ok")])
    pid = start(manager, account, "go")
    assert_receive {:completed, _}, 5000

    result = ask_result(SubagentProcess.get_state(pid).run_id)
    assert result.payload["kind"] == "ask_failed"
    assert result.payload["data"]["reason"] == "agent_paused"
    assert runs_of(door) == []
  end

  describe "resuming a parent parked on an ask" do
    defp crashed_parent(account, manager, child_run_id, deadline_at) do
      args = %{"agent" => "sam", "door" => "family", "message" => "hi"}
      tool_calls = [%{"id" => "call_ask", "name" => "ask_agent", "arguments" => args}]

      {:ok, run} =
        Runs.create_run(%{subagent_id: manager.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "running"})

      Runs.append_event(run, %{event_type: "run_started", source: "system"})

      Runs.append_event(run, %{
        event_type: "llm_response",
        source: "system",
        payload: %{"content" => "", "tool_calls" => tool_calls, "finish_reason" => "tool_call", "step" => 1, "usage" => %{}}
      })

      Runs.append_event(run, %{event_type: "tool_call", source: "system", payload: %{"tool_call_id" => "call_ask", "name" => "ask_agent", "arguments" => args, "step" => 1}})

      Runs.append_event(run, %{
        event_type: "subagent_launched",
        source: "system",
        payload: %{
          "tool_call_id" => "call_ask",
          "tool" => "ask_agent",
          "child_agent_name" => "sam-family",
          "child_run_id" => to_string(child_run_id),
          "agent" => "sam",
          "door" => "family",
          "deadline_at" => DateTime.to_iso8601(deadline_at),
          "step" => 1
        }
      })

      run
    end

    defp door_run(account, door, attrs) do
      {:ok, run} =
        Runs.create_run(Map.merge(%{subagent_id: door.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "hi"}, status: "running", depth: 1}, attrs))

      run
    end

    defp resume(manager, account, run) do
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{manager.id}")
      {:ok, pid} = SubagentProcess.start_link(subagent_id: manager.id, account_id: account.id, resume_run_id: run.id)
      pid
    end

    test "adopts an answer that arrived while it was down", ctx do
      %{account: account, manager: manager, door: door} = ctx
      done = door_run(account, door, %{status: "completed", output: "yes"})
      parent = crashed_parent(account, manager, done.id, DateTime.add(DateTime.utc_now(), 3600))

      LLM.set_responses([text("Sam said yes.")])
      resume(manager, account, parent)
      assert_receive {:completed, _}, 5000

      result = ask_result(parent.id)
      assert result.payload["kind"] == "ask_answered"
      assert result.payload["content"] == "yes"
      assert result.payload["data"]["agent"] == "sam"
      assert runs_of(door) |> Enum.map(& &1.id) == [done.id]
    end

    test "keeps the deadline it set: one that passed while down times out", ctx do
      %{account: account, manager: manager, door: door} = ctx
      waiting = door_run(account, door, %{status: "waiting"})
      parent = crashed_parent(account, manager, waiting.id, DateTime.add(DateTime.utc_now(), -5))

      LLM.set_responses([text("No answer.")])
      resume(manager, account, parent)
      assert_receive {:completed, _}, 5000

      assert ask_result(parent.id).payload["kind"] == "ask_timed_out"
      assert Runs.get_run!(waiting.id).status == "failed"
    end
  end
end
