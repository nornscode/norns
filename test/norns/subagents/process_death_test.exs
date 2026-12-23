defmodule Norns.Subagents.ProcessDeathTest do
  @moduledoc """
  Guarantees 2 and 3 of `docs/reliability.md`, with the node up.

  2. Each conversation has at most one active run, and the process that
     holds a conversation answers for one run by ID.
  3. Accepted work survives the death of the subagent process that held it.

  Every test kills one supervised subagent process with `:kill` (no
  `terminate/2`, nothing flushed) while the application, the database and
  the test worker stay up. That is the case `ResumeSubagents` does not
  cover: it runs once, at boot.

  Tests tagged `:known_defect` assert the guarantee and fail on the
  baseline (`ca78c86`). They are excluded by default; run them with
  `mix test --only known_defect`. Untagged tests pin behaviour that already
  holds and that a fix must keep.
  """

  use Norns.DataCase, async: false

  alias Norns.Conversations
  alias Norns.Runs
  alias Norns.Runs.Run
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM
  alias Norns.Workers.ResumeSubagents

  @active ["pending", "running", "waiting"]

  setup do
    account = create_account()
    subagent = create_subagent(account)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, subagent: subagent}
  end

  # -- Helpers --

  defp ask(question),
    do: %{
      content: [%{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => question}}],
      stop_reason: "tool_use"
    }

  defp wait(seconds),
    do: %{
      content: [%{"type" => "tool_use", "id" => "call_wait", "name" => "wait", "input" => %{"seconds" => seconds}}],
      stop_reason: "tool_use"
    }

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  # Start a run through the real entry point (supervised, registered) and
  # wait for it to park on its question.
  defp parked_on_question(ctx, key, question) do
    LLM.set_responses([ask(question)])
    {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "Help me", conversation_key: key)
    assert_receive {:waiting_for_user, %{question: ^question}}, 5000
    {:ok, pid} = Registry.lookup(ctx.account.id, ctx.subagent.id, key)
    # The broadcast goes out before the row turns "waiting"; a call returns
    # only once the callback that parked has finished, so the kill below
    # never lands mid-query.
    assert SubagentProcess.get_state(pid).status == :waiting
    {Runs.get_run!(run_id), pid}
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1000
    # Let the registry drop the name.
    eventually(fn -> if Process.alive?(pid), do: nil, else: :ok end)
  end

  defp active_runs(conversation_id) do
    Repo.all(
      from r in Run,
        where: r.conversation_id == ^conversation_id and r.status in @active,
        order_by: r.id,
        select: r.id
    )
  end

  defp conversation_id(ctx, key) do
    {:ok, c} = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, key)
    c.id
  end

  defp live_run_id(ctx, key) do
    case Registry.lookup(ctx.account.id, ctx.subagent.id, key) do
      {:ok, pid} -> SubagentProcess.get_state(pid).run_id
      :error -> nil
    end
  end

  defp event_count(run_id, type), do: run_id |> Runs.list_events() |> Enum.count(&(&1.event_type == type))

  defp eventually(fun, tries \\ 30) do
    case fun.() do
      falsy when falsy in [nil, false] and tries > 0 ->
        Process.sleep(100)
        eventually(fun, tries - 1)

      falsy when falsy in [nil, false] ->
        flunk("never happened")

      value ->
        value
    end
  end

  # -- Baseline facts --

  describe "baseline" do
    test "a killed subagent process is not restarted and its run row stays active", ctx do
      {run, pid} = parked_on_question(ctx, "c-baseline", "Proceed?")
      kill(pid)
      Process.sleep(500)

      # restart: :temporary — nothing brings it back while the node is up.
      assert Registry.lookup(ctx.account.id, ctx.subagent.id, "c-baseline") == :error
      assert Runs.get_run!(run.id).status == "waiting"
      assert Registry.reply_to_human(ctx.account.id, run, "yes") == {:error, :not_running}
    end

    test "boot recovery re-parks the original question, and a later send answers it", ctx do
      {run, pid} = parked_on_question(ctx, "c-boot", "Proceed?")
      kill(pid)

      ResumeSubagents.resume_orphans()
      assert_receive {:waiting_for_user, %{question: "Proceed?"}}, 5000
      assert live_run_id(ctx, "c-boot") == run.id

      LLM.set_responses([text("Done.")])
      assert {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "yes", conversation_key: "c-boot")
      assert run_id == run.id
      assert_receive {:completed, %{output: "Done."}}, 5000

      assert Runs.get_run!(run.id).status == "completed"
      assert active_runs(run.conversation_id) == []
      # The question was asked once by the model; recovery did not call it again.
      assert event_count(run.id, "llm_request") == 2
    end
  end

  # -- Guarantee 3: accepted work survives process death --

  describe "isolated process death (guarantee 3)" do
    @tag :known_defect
    test "the original question is answerable again without a node restart", ctx do
      {run, pid} = parked_on_question(ctx, "c-q", "Ship it?")
      kill(pid)

      assert_receive {:waiting_for_user, %{question: "Ship it?"}}, 3000
      assert live_run_id(ctx, "c-q") == run.id

      LLM.set_responses([text("Shipped.")])
      assert :ok = Registry.reply_to_human(ctx.account.id, run, "yes")
      assert_receive {:completed, %{output: "Shipped."}}, 5000
      assert Runs.get_run!(run.id).status == "completed"
      assert event_count(run.id, "waiting_for_user") == 2
      assert event_count(run.id, "llm_request") == 2
    end

    @tag :known_defect
    test "a wait keeps its original deadline", ctx do
      LLM.set_responses([wait(2), text("Woke.")])
      {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "Nap", conversation_key: "c-wait")
      assert_receive {:waiting_timer, %{seconds: 2}}, 5000
      started = System.monotonic_time(:millisecond)
      {:ok, pid} = Registry.lookup(ctx.account.id, ctx.subagent.id, "c-wait")

      Process.sleep(1000)
      kill(pid)

      # Re-armed with what is left (about 1 s), not the full 2 s.
      assert_receive {:waiting_timer, %{seconds: left}}, 3000
      assert left <= 1
      assert_receive {:completed, %{output: "Woke."}}, 4000
      assert System.monotonic_time(:millisecond) - started < 3500
      assert Runs.get_run!(run_id).status == "completed"
    end

    @tag :known_defect
    test "a pending child keeps its identity when the parent dies", ctx do
      child = create_subagent(ctx.account, %{name: "child-agent"})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{child.id}")

      child_run = parked_child(ctx.account, child)
      parent_run = parent_awaiting_child(ctx.account, ctx.subagent, child_run.id)

      {:ok, parent_pid} = Registry.resume_subagent(parent_run.id, ctx.subagent.id, ctx.account.id)
      # The parent restarts the parked child and waits on it.
      assert_receive {:waiting_for_user, %{question: "Which one?"}}, 5000
      assert SubagentProcess.get_state(parent_pid).status == :awaiting_tools

      kill(parent_pid)

      # A process holds the parent run again before the child answers.
      eventually(fn -> live_run_id(ctx, "default") == parent_run.id end)

      LLM.set_responses([text("The second one."), text("Child chose the second one.")])
      {:ok, child_pid} = Registry.lookup(ctx.account.id, child.id, "default")
      assert :ok = SubagentProcess.reply_to_human(child_pid, "the second one")

      parent_id = ctx.subagent.id
      assert_receive {:completed, %{subagent_id: ^parent_id}}, 5000

      assert Repo.all(from r in Run, where: r.subagent_id == ^child.id, select: r.id) == [child_run.id]
      assert Runs.get_run!(parent_run.id).status == "completed"
      assert event_count(parent_run.id, "subagent_launched") == 1
    end
  end

  # -- Guarantee 2: one active run per conversation, owned by run ID --

  describe "competing sends after process death (guarantee 2)" do
    @tag :known_defect
    test "a message after the death answers the parked run instead of opening a second", ctx do
      {run, pid} = parked_on_question(ctx, "c-send", "Proceed?")
      kill(pid)

      LLM.set_responses([text("Proceeding."), text("Fresh run.")])
      {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "yes", conversation_key: "c-send")

      assert run_id == run.id
      assert_receive {:completed, %{output: "Proceeding."}}, 5000
      assert active_runs(run.conversation_id) == []
      assert Runs.get_run!(run.id).status == "completed"
    end

    @tag :known_defect
    test "send first, then boot recovery: still one active run", ctx do
      {run, pid} = parked_on_question(ctx, "c-race-a", "Proceed?")
      kill(pid)

      # The new send gets the conversation first; recovery comes second.
      LLM.set_responses([ask("Something else?")])
      {:ok, _} = Registry.send_message(ctx.account.id, ctx.subagent.id, "hello", conversation_key: "c-race-a")
      assert_receive {:waiting_for_user, %{question: "Something else?"}}, 5000
      ResumeSubagents.resume_orphans()
      Process.sleep(200)

      assert length(active_runs(run.conversation_id)) <= 1
      # Whatever holds the conversation answers for the run that is active.
      assert active_runs(run.conversation_id) == [live_run_id(ctx, "c-race-a")]
    end

    @tag :known_defect
    test "two senders racing recovery: one active run, owned by its ID", ctx do
      {run, pid} = parked_on_question(ctx, "c-race-b", "Proceed?")
      kill(pid)
      LLM.set_responses([text("A."), text("B."), text("C.")])

      tasks =
        for msg <- ["one", "two"] do
          Task.async(fn -> Registry.send_message(ctx.account.id, ctx.subagent.id, msg, conversation_key: "c-race-b") end)
        end ++ [Task.async(fn -> ResumeSubagents.resume_orphans() end)]

      Enum.each(tasks, &Task.await(&1, 10_000))
      Process.sleep(500)

      runs = Repo.all(from r in Run, where: r.conversation_id == ^run.conversation_id, order_by: r.id)
      active = for r <- runs, r.status in @active, do: r.id

      assert length(active) <= 1
      if active != [], do: assert(active == [live_run_id(ctx, "c-race-b")])
      # The original run is the one the senders met: no other run was opened
      # while it was still unanswered.
      assert Enum.map(runs, & &1.id) == [run.id] or Runs.get_run!(run.id).status not in @active
    end

    test "two live senders on a working conversation: one run, the other is busy", ctx do
      LLM.set_responses([{:hold, self()}, text("ok")])
      {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "first", conversation_key: "c-live")
      assert_receive {:llm_held, llm}, 5000

      assert {:error, :busy} =
               Registry.send_message(ctx.account.id, ctx.subagent.id, "second", conversation_key: "c-live")

      send(llm, {:release, text("ok")})
      assert_receive {:completed, _}, 5000
      assert active_runs(conversation_id(ctx, "c-live")) == []
      assert Repo.aggregate(from(r in Run, where: r.conversation_id == ^conversation_id(ctx, "c-live")), :count) == 1
      assert Runs.get_run!(run_id).status == "completed"
    end
  end

  describe "ownership by run ID (guarantee 2)" do
    @tag :known_defect
    test "a reply for a dead run does not answer a newer run's question", ctx do
      {old, pid} = parked_on_question(ctx, "c-own", "Old question?")
      kill(pid)

      # A newer run takes the conversation and parks on its own question.
      LLM.set_responses([ask("New question?")])
      {:ok, new_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "hi", conversation_key: "c-own")

      if new_id != old.id do
        assert_receive {:waiting_for_user, %{question: "New question?"}}, 5000
        before = Runs.list_events(new_id)

        # The old run's reply must not land on the new run.
        assert {:error, _} = Registry.reply_to_human(ctx.account.id, old, "answer for old")
        assert Runs.list_events(new_id) == before
        assert Runs.get_run!(new_id).status == "waiting"
      end
    end

    @tag :known_defect
    test "boot recovery does not skip a run because its conversation holds another", ctx do
      {old, pid} = parked_on_question(ctx, "c-skip", "Old question?")
      kill(pid)

      LLM.set_responses([ask("New question?")])
      {:ok, _} = Registry.send_message(ctx.account.id, ctx.subagent.id, "hi", conversation_key: "c-skip")
      assert_receive {:waiting_for_user, %{question: "New question?"}}, 5000

      ResumeSubagents.resume_orphans()
      Process.sleep(200)

      # Either the old run is held again or it was settled; it is never
      # left active with nothing holding it.
      old = Runs.get_run!(old.id)
      assert old.status not in @active or live_run_id(ctx, "c-skip") == old.id
    end
  end

  # -- Fixtures for the child case (same shape as ProcessSubagentRecoveryTest) --

  defp parked_child(account, child) do
    {:ok, run} =
      Runs.create_run(%{
        subagent_id: child.id,
        account_id: account.id,
        trigger_type: "message",
        input: %{"user_message" => "Do the thing"},
        status: "waiting",
        depth: 1
      })

    Runs.append_event(run, %{event_type: "run_started", source: "system"})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{
        "content" => "",
        "tool_calls" => [%{"id" => "call_ask", "name" => "ask_human", "arguments" => %{"question" => "Which one?"}}],
        "finish_reason" => "tool_call",
        "step" => 1,
        "usage" => %{}
      }
    })

    Runs.append_event(run, %{
      event_type: "waiting_for_user",
      source: "system",
      payload: %{"tool_call_id" => "call_ask", "question" => "Which one?", "step" => 1}
    })

    run
  end

  defp parent_awaiting_child(account, parent, child_run_id) do
    {:ok, c} = Conversations.find_or_create_conversation(parent.id, account.id, "default")
    call = %{"id" => "call_launch", "name" => "launch_agent", "arguments" => %{"agent_name" => "child-agent", "message" => "Do the thing"}}

    {:ok, run} =
      Runs.create_run(%{
        subagent_id: parent.id,
        account_id: account.id,
        conversation_id: c.id,
        trigger_type: "message",
        input: %{"user_message" => "Delegate this"},
        status: "running"
      })

    Runs.append_event(run, %{event_type: "run_started", source: "system"})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{"content" => "", "tool_calls" => [call], "finish_reason" => "tool_call", "step" => 1, "usage" => %{}}
    })

    Runs.append_event(run, %{
      event_type: "tool_call",
      source: "system",
      payload: %{"tool_call_id" => "call_launch", "name" => "launch_agent", "arguments" => call["arguments"], "step" => 1}
    })

    Runs.append_event(run, %{
      event_type: "subagent_launched",
      source: "system",
      payload: %{"tool_call_id" => "call_launch", "child_agent_name" => "child-agent", "child_run_id" => to_string(child_run_id), "step" => 1}
    })

    run
  end
end
