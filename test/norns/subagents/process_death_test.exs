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

  Each test asserts the guarantee. Those under "isolated process death",
  "competing sends" and "ownership" failed on the baseline (`ca78c86`),
  where nothing restarted a dead process and a send after the death opened
  a second run.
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

  # The registry drops a dead process's name a moment after it dies, so a
  # lookup can still return it: that is no holder either.
  defp live_run_id(ctx, key) do
    case Registry.lookup(ctx.account.id, ctx.subagent.id, key) do
      {:ok, pid} ->
        try do
          SubagentProcess.get_state(pid).run_id
        catch
          :exit, _ -> nil
        end

      :error ->
        nil
    end
  end

  defp live_status(ctx, key) do
    case Registry.lookup(ctx.account.id, ctx.subagent.id, key) do
      {:ok, pid} ->
        try do
          SubagentProcess.get_state(pid).status
        catch
          :exit, _ -> nil
        end

      :error ->
        nil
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
    test "a send after the death meets the dead run, so no newer run can take its answer", ctx do
      {old, pid} = parked_on_question(ctx, "c-own", "Old question?")
      kill(pid)

      LLM.set_responses([text("Done.")])
      {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "the answer", conversation_key: "c-own")

      # The message answered the parked run; it did not open a second one.
      assert run_id == old.id
      assert_receive {:completed, %{output: "Done."}}, 5000
      assert Repo.all(from r in Run, where: r.conversation_id == ^old.conversation_id, select: r.id) == [old.id]
      answer = old.id |> Runs.list_events() |> Enum.find(&(&1.event_type == "tool_result"))
      assert answer.payload["content"] == "the answer"
    end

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

  # -- Rows recovery finds --

  describe "pending rows" do
    test "a run that died between its insert and its start is resumed and runs", ctx do
      c = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, "c-pending") |> elem(1)
      {:ok, run} =
        Runs.create_run(%{
          subagent_id: ctx.subagent.id,
          account_id: ctx.account.id,
          conversation_id: c.id,
          trigger_type: "message",
          input: %{"user_message" => "Hello"},
          status: "pending"
        })

      Runs.append_event(run, %{event_type: "run_started", source: "system"})

      LLM.set_responses([text("Hi.")])
      ResumeSubagents.resume_orphans()

      assert_receive {:completed, %{output: "Hi."}}, 5000
      assert Runs.get_run!(run.id).status == "completed"
    end

    test "a pending run with no log is retried a bounded number of times, then failed", ctx do
      c = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, "c-empty") |> elem(1)
      {:ok, run} =
        Runs.create_run(%{
          subagent_id: ctx.subagent.id,
          account_id: ctx.account.id,
          conversation_id: c.id,
          trigger_type: "message",
          input: %{"user_message" => "Hello"},
          status: "pending"
        })

      # Every resume stops at once (`{:resume_failed, :no_events}`).
      ResumeSubagents.resume_orphans()

      run = eventually(fn -> match?(%{status: "failed"}, r = Runs.get_run!(run.id)) && r end)
      assert run.failure_metadata["error_code"] == "recovery_exhausted"
      assert event_count(run.id, "run_failed") == 1
      assert Registry.lookup(ctx.account.id, ctx.subagent.id, "c-empty") == :error
    end
  end

  describe "stale active rows" do
    test "an idle process takes up its conversation's stale run before a message", ctx do
      LLM.set_responses([text("First.")])
      {:ok, _} = Registry.send_message(ctx.account.id, ctx.subagent.id, "one", conversation_key: "c-stale")
      assert_receive {:completed, %{output: "First."}}, 5000

      # A run left active in the conversation, parked on a question, that
      # the idle process here does not hold.
      c = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, "c-stale") |> elem(1)
      stale = parked_fixture(ctx, c, "Still there?")

      LLM.set_responses([text("Answered.")])
      assert {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "yes", conversation_key: "c-stale")
      assert run_id == stale.id
      assert_receive {:completed, %{output: "Answered."}}, 5000
      assert active_runs(c.id) == []
    end

    test "boot recovery tells the idle process on the conversation to take the run up", ctx do
      LLM.set_responses([text("First.")])
      {:ok, _} = Registry.send_message(ctx.account.id, ctx.subagent.id, "one", conversation_key: "c-adopt")
      assert_receive {:completed, %{output: "First."}}, 5000

      c = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, "c-adopt") |> elem(1)
      stale = parked_fixture(ctx, c, "Adopt me?")

      ResumeSubagents.resume_orphans()
      assert_receive {:waiting_for_user, %{question: "Adopt me?"}}, 5000
      assert live_run_id(ctx, "c-adopt") == stale.id
    end

    test "two active runs in one conversation: nothing chooses, a send is busy", ctx do
      c = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, "c-dup") |> elem(1)
      a = parked_fixture(ctx, c, "A?")
      b = parked_fixture(ctx, c, "B?")

      ResumeSubagents.resume_orphans()
      assert {:error, :busy} = Registry.send_message(ctx.account.id, ctx.subagent.id, "hi", conversation_key: "c-dup")
      Process.sleep(200)

      assert active_runs(c.id) == [a.id, b.id]
      assert live_run_id(ctx, "c-dup") == nil
      assert event_count(a.id, "llm_request") == 0
      assert event_count(b.id, "llm_request") == 0
    end
  end

  describe "steer under the one-active-run index" do
    setup do
      Repo.query!(Norns.Runs.ActiveRuns.create_index_sql())
      :ok
    end

    test "the old run ends before its successor exists, in one handover", ctx do
      subagent = create_subagent(ctx.account, %{model_config: %{"input_policy" => "steer", "debounce_ms" => 0}})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

      LLM.set_responses([{:hold, self()}, text("Steered.")])
      {:ok, old_id} = Registry.send_message(ctx.account.id, subagent.id, "first", conversation_key: "c-steer")
      assert_receive {:llm_held, llm}, 5000

      {:ok, new_id} = Registry.send_message(ctx.account.id, subagent.id, "actually this", conversation_key: "c-steer")
      assert new_id != old_id
      assert_receive {:completed, %{output: "Steered."}}, 5000
      send(llm, {:release, text("late")})

      old = Runs.get_run!(old_id)
      assert old.status == "superseded"
      assert old.superseded_by_run_id == new_id
      [ended] = old_id |> Runs.list_events() |> Enum.filter(&(&1.event_type == "run_superseded"))
      assert ended.payload["superseded_by_run_id"] == new_id
      assert Runs.get_run!(new_id).status == "completed"
      assert Runs.get_run!(new_id).input["supersedes_run_id"] == old_id
    end
  end

  # -- What recovery must leave alone --

  describe "cancellation, pause and archive" do
    test "a run cancelled after its process died stays cancelled", ctx do
      {run, pid} = parked_on_question(ctx, "c-cancel", "Proceed?")
      kill(pid)
      {:ok, _} = Norns.Runs.Cancel.cancel(Runs.get_run!(run.id))
      Process.sleep(300)

      run = Runs.get_run!(run.id)
      assert run.status == "failed"
      assert run.failure_metadata["error_code"] == "cancelled"
      assert event_count(run.id, "run_failed") == 1
      assert active_runs(run.conversation_id) == []
    end

    test "a paused Agent's run is not recovered until the Agent resumes", ctx do
      {:ok, agent} = Norns.Agents.create_agent(ctx.account.id, %{name: "Pausable", slug: "pausable-#{System.unique_integer([:positive])}"})
      subagent = create_subagent(ctx.account, %{agent_id: agent.id})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      ctx = %{ctx | subagent: subagent}

      {run, pid} = parked_on_question(ctx, "c-paused", "Proceed?")
      # Paused behind the run's back (a pause would cancel it): recovery
      # must not bring work back for a paused Agent.
      Repo.update_all(from(a in Norns.Agents.Agent, where: a.id == ^agent.id), set: [paused_at: DateTime.utc_now()])
      kill(pid)
      ResumeSubagents.resume_orphans()
      Process.sleep(300)

      assert live_run_id(ctx, "c-paused") == nil
      assert Runs.get_run!(run.id).status == "waiting"

      {:ok, _} = Norns.Agents.Control.resume(Repo.get!(Norns.Agents.Agent, agent.id))
      ResumeSubagents.resume_orphans()
      assert_receive {:waiting_for_user, %{question: "Proceed?"}}, 5000
      assert live_run_id(ctx, "c-paused") == run.id
    end

    test "archiving stops the process and its run, and nothing brings them back", ctx do
      {run, _pid} = parked_on_question(ctx, "c-archive", "Proceed?")
      :ok = Norns.Subagents.archive(ctx.account.id, ctx.subagent.id, force: true)
      ResumeSubagents.resume_orphans()
      Process.sleep(300)

      assert live_run_id(ctx, "c-archive") == nil
      assert Runs.get_run!(run.id).status == "failed"
      assert active_runs(run.conversation_id) == []
    end
  end

  describe "node restart" do
    test "every parked run is back within the bound, each on its own question", ctx do
      parked = for i <- 1..3, do: parked_on_question(ctx, "c-node-#{i}", "Q#{i}?")

      # The node going down: every subagent process at once.
      for {_run, pid} <- parked, do: kill(pid)

      started = System.monotonic_time(:millisecond)
      ResumeSubagents.resume_orphans()
      for i <- 1..3 do
        question = "Q#{i}?"
        assert_receive {:waiting_for_user, %{question: ^question}}, 5000
      end

      elapsed = System.monotonic_time(:millisecond) - started

      assert elapsed < 2_000, "recovery took #{elapsed} ms"

      for {{run, _}, i} <- Enum.with_index(parked, 1) do
        assert live_run_id(ctx, "c-node-#{i}") == run.id
        assert event_count(run.id, "llm_request") == 1
      end
    end
  end

  # -- PR #217 review --

  describe "one gate for every resume (review finding 2)" do
    setup ctx do
      child = create_subagent(ctx.account, %{name: "child-agent"})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{child.id}")
      %{child: child}
    end

    defp boot_parent_over(ctx, child_run) do
      parent_run = parent_awaiting_child(ctx.account, ctx.subagent, child_run.id)
      ResumeSubagents.resume_orphans()
      eventually(fn -> live_run_id(ctx, "default") == parent_run.id end)
      {:ok, parent_pid} = Registry.lookup(ctx.account.id, ctx.subagent.id, "default")
      assert SubagentProcess.get_state(parent_pid).status == :awaiting_tools
      Process.sleep(300)
      parent_run
    end

    defp assert_left_alone(ctx, child_run) do
      assert Registry.lookup(ctx.account.id, ctx.child.id, "default") == :error
      assert Registry.run_holder(child_run.id) == :error
      refute_received {:waiting_for_user, %{question: "Which one?"}}
      assert Runs.get_run!(child_run.id).status == "waiting"
      assert event_count(child_run.id, "llm_request") == 0
    end

    test "a parent replaying its launch does not bring back a child with a duplicate active run", ctx do
      {:ok, c} = Conversations.find_or_create_conversation(ctx.child.id, ctx.account.id, "default")
      child_run = parked_child(ctx.account, ctx.child)
      {:ok, child_run} = Runs.update_run(child_run, %{conversation_id: c.id})
      other = parked_fixture(%{ctx | subagent: ctx.child}, c, "Other?")

      boot_parent_over(ctx, child_run)

      assert_left_alone(ctx, child_run)
      assert Runs.get_run!(other.id).status == "waiting"
      assert Registry.resume_subagent(child_run.id, ctx.child.id, ctx.account.id) == {:error, :duplicate_active_runs}
    end

    test "nor a child whose Agent is paused", ctx do
      {:ok, agent} = Norns.Agents.create_agent(ctx.account.id, %{name: "Child agent", slug: "child-#{System.unique_integer([:positive])}"})
      Repo.update_all(from(s in Norns.Subagents.Subagent, where: s.id == ^ctx.child.id), set: [agent_id: agent.id])
      Repo.update_all(from(a in Norns.Agents.Agent, where: a.id == ^agent.id), set: [paused_at: DateTime.utc_now()])
      child_run = parked_child(ctx.account, ctx.child)

      boot_parent_over(ctx, child_run)

      assert_left_alone(ctx, child_run)
      assert Registry.resume_subagent(child_run.id, ctx.child.id, ctx.account.id) == {:error, :paused}
    end

    test "nor an archived child", ctx do
      child_run = parked_child(ctx.account, ctx.child)
      Repo.update_all(from(s in Norns.Subagents.Subagent, where: s.id == ^ctx.child.id), set: [archived_at: DateTime.utc_now()])

      boot_parent_over(ctx, child_run)

      assert_left_alone(ctx, child_run)
      assert Registry.resume_subagent(child_run.id, ctx.child.id, ctx.account.id) == {:error, :archived}
    end
  end

  describe "a death after accepting a message (review finding 4)" do
    test "is not reported as busy: the run was taken, and recovery carries it on", ctx do
      LLM.set_responses([text("Done.")])
      test = self()

      sender =
        Task.async(fn ->
          Registry.send_message(ctx.account.id, ctx.subagent.id, "do it",
            conversation_key: "c-accepted",
            test_pid: test,
            test_hooks: [:before_send_reply]
          )
        end)

      # The run has started and its first event is logged; the reply has
      # not gone out.
      assert_receive {:runtime_hook, :before_send_reply, %{run_id: run_id}}, 5000
      assert "run_started" in Enum.map(Runs.list_events(run_id), & &1.event_type)
      {:ok, pid} = Registry.lookup(ctx.account.id, ctx.subagent.id, "c-accepted")
      send(pid, {:runtime_hook_reply, :before_send_reply, :crash})

      assert Task.await(sender) == {:error, :indeterminate}

      # Not refused: the accepted run finishes, and it is the only one.
      assert_receive {:completed, %{run_id: ^run_id, output: "Done."}}, 5000
      assert [%{id: ^run_id}] = Runs.list_runs(ctx.subagent.id)
    end
  end

  describe "an orphan end against a process taking the run up (review finding 5)" do
    test "a run a process has claimed is not ended under it", ctx do
      c = %{id: conversation_id(ctx, "c-claimed")}
      run = parked_fixture(ctx, c, "Go?")
      test = self()

      # A process mid-adoption: it has claimed the run and not yet read its log.
      holder =
        spawn(fn ->
          :ok = Registry.claim_run(run.id)
          send(test, :claimed)
          receive do: (:stop -> :ok)
        end)

      assert_receive :claimed
      error = Norns.Runtime.Errors.classify({:policy, :recovery_exhausted, "gave up"})
      assert Norns.Runs.Cancel.fail_orphan(Runs.get_run!(run.id), error) == {:error, :held}
      assert Runs.get_run!(run.id).status == "waiting"
      assert event_count(run.id, "run_failed") == 0
      send(holder, :stop)
    end

    test "an orphan ended first is settled, never resurrected, by the process that comes for it", ctx do
      c = %{id: conversation_id(ctx, "c-ended-first")}
      run = parked_fixture(ctx, c, "Go?")

      {:ok, _} = Norns.Runs.Cancel.cancel(Runs.get_run!(run.id))
      {:ok, pid} = Registry.resume_subagent(run.id, ctx.subagent.id, ctx.account.id, conversation_key: "c-ended-first")
      ref = Process.monitor(pid)
      Process.sleep(300)

      assert Runs.get_run!(run.id).status == "failed"
      assert event_count(run.id, "run_failed") == 1
      assert event_count(run.id, "llm_request") == 0
      refute_received {:waiting_for_user, %{question: "Go?"}}

      # Settled on the ended log: idle, nothing under way.
      if Process.alive?(pid), do: assert(SubagentProcess.get_state(pid).status == :idle)
      Process.demonitor(ref, [:flush])
    end

    test "cancelling a stale snapshot of a run its idle process finished is :finished", ctx do
      LLM.set_responses([{:hold, self()}])
      {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "quick one", conversation_key: "c-stale")
      assert_receive {:llm_held, llm}, 5000
      stale = Runs.get_run!(run_id)
      assert stale.status == "running"

      send(llm, {:release, text("Done.")})
      assert_receive {:completed, %{run_id: ^run_id}}, 5000
      {:ok, pid} = Registry.lookup(ctx.account.id, ctx.subagent.id, "c-stale")
      assert SubagentProcess.get_state(pid).status == :idle
      # The idle process still holds its claim on the finished run.
      assert Registry.run_holder(run_id) == {:ok, pid}

      assert Norns.Runs.Cancel.cancel(stale) == {:error, :finished}
      assert Runs.get_run!(run_id).status == "completed"
      assert event_count(run_id, "run_failed") == 0
      assert event_count(run_id, "run_completed") == 1
      assert SubagentProcess.get_state(pid).status == :idle
    end

    test "racing many times, a run ends up either ended or held, never both", ctx do
      for i <- 1..15 do
        key = "c-race-#{i}"
        run = parked_fixture(ctx, %{id: conversation_id(ctx, key)}, "Go #{i}?")
        error = Norns.Runtime.Errors.classify({:policy, :recovery_exhausted, "gave up"})

        ender = Task.async(fn -> Norns.Runs.Cancel.fail_orphan(Runs.get_run!(run.id), error) end)
        resumer = Task.async(fn -> Registry.resume_subagent(run.id, ctx.subagent.id, ctx.account.id, conversation_key: key) end)
        ended = Task.await(ender)
        Task.await(resumer)
        Process.sleep(150)

        final = Runs.get_run!(run.id)

        case ended do
          {:ok, _} ->
            assert final.status == "failed"
            assert event_count(run.id, "llm_request") == 0
            assert live_status(ctx, key) in [nil, :idle]

          {:error, :held} ->
            assert final.status == "waiting"
            assert event_count(run.id, "run_failed") == 0
            assert live_run_id(ctx, key) == run.id
        end
      end
    end
  end

  describe "with approval identity and ownership (merged from main)" do
    test "a recovered run takes an answer naming its question, and refuses a stale one", ctx do
      {run, pid} = parked_on_question(ctx, "c-qid", "Proceed?")
      [{question_id, _}] = Runs.questions(run.id)
      kill(pid)

      # Recovery re-parks the same question under the same identity.
      assert_receive {:waiting_for_user, %{question: "Proceed?", question_id: ^question_id}}, 5000
      eventually(fn -> live_run_id(ctx, "c-qid") == run.id end)

      assert {:error, {:stale_question, %{"question_id" => ^question_id}}} =
               Registry.answer_question(ctx.account.id, run, "yes", question_id: "9:call_other")

      LLM.set_responses([text("Proceeding.")])
      assert {:ok, %{"question_id" => ^question_id}} = Registry.answer_question(ctx.account.id, run, "yes", question_id: question_id)
      assert_receive {:completed, %{run_id: run_id, output: "Proceeding."}}, 5000
      assert run_id == run.id
      assert [_] = Runs.list_runs(ctx.subagent.id)
    end

    test "no resume path starts a run under a subagent that does not own it", ctx do
      other = create_subagent(ctx.account)
      run = parked_fixture(ctx, %{id: conversation_id(ctx, "c-foreign")}, "Go?")

      assert {:error, :run_not_found} = Registry.resume_subagent(run.id, other.id, ctx.account.id, conversation_key: "c-foreign")
      assert Registry.run_holder(run.id) == :error
      assert Registry.lookup(ctx.account.id, other.id, "c-foreign") == :error
      assert Runs.get_run!(run.id).status == "waiting"
    end
  end

  describe "keyless sends (review finding 8)" do
    test "never answer a parked run in a conversation an earlier boot's counter named", ctx do
      next = System.unique_integer([:positive])

      parked =
        for n <- (next + 1)..(next + 50) do
          parked_fixture(ctx, %{id: conversation_id(ctx, "run_#{n}")}, "Earlier #{n}?")
        end

      LLM.set_responses([text("Fresh.")])
      {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "new work")
      assert_receive {:completed, %{run_id: ^run_id, output: "Fresh."}}, 5000

      run = Runs.get_run!(run_id) |> Repo.preload(:conversation)
      assert run.conversation.key =~ ~r/^run_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
      refute run_id in Enum.map(parked, & &1.id)

      for p <- parked do
        assert Runs.get_run!(p.id).status == "waiting"
        assert event_count(p.id, "user_message") == 0
      end
    end
  end

  defp parked_fixture(ctx, conversation, question) do
    {:ok, run} =
      Runs.create_run(%{
        subagent_id: ctx.subagent.id,
        account_id: ctx.account.id,
        conversation_id: conversation.id,
        trigger_type: "message",
        input: %{"user_message" => "Ask me"},
        status: "waiting"
      })

    Runs.append_event(run, %{event_type: "run_started", source: "system"})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{
        "content" => "",
        "tool_calls" => [%{"id" => "call_ask", "name" => "ask_human", "arguments" => %{"question" => question}}],
        "finish_reason" => "tool_call",
        "step" => 1,
        "usage" => %{}
      }
    })

    Runs.append_event(run, %{
      event_type: "waiting_for_user",
      source: "system",
      payload: %{"tool_call_id" => "call_ask", "question" => question, "step" => 1}
    })

    run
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
