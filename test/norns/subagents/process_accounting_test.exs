defmodule Norns.Subagents.ProcessAccountingTest do
  @moduledoc """
  Reliability guarantee 7, accounting belongs to the run (docs/reliability.md).

  A run's `input_tokens` / `output_tokens` columns must equal the usage its
  own log records (`llm_response` and `context_compacted` events), across
  process reuse, replay and results that come back after an interruption.
  A paid call must be recorded somewhere, and never on a run that did not
  make it.

  Tests tagged `:open_defect` assert the contract and fail on the baseline
  (`ca78c86`). They are excluded by default; run them with
  `mix test --only open_defect`.
  """
  use Norns.DataCase, async: false

  alias Norns.Runs
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.{Registry, Replay}
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, subagent: subagent}
  end

  defp text(t, usage), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn", usage: usage}

  defp search(id, usage) do
    %{
      content: [%{"type" => "tool_use", "id" => id, "name" => "web_search", "input" => %{"query" => "q"}}],
      stop_reason: "tool_use",
      usage: usage
    }
  end

  defp u(i, o), do: %{input_tokens: i, output_tokens: o}

  # What the run's own log says it spent.
  defp logged_usage(run_id) do
    run_id
    |> Runs.list_events()
    |> Enum.filter(&(&1.event_type in ["llm_response", "context_compacted"]))
    |> Enum.reduce({0, 0}, fn %{payload: %{"usage" => usage}}, {i, o} ->
      {i + (usage["input_tokens"] || 0), o + (usage["output_tokens"] || 0)}
    end)
  end

  defp columns(run_id) do
    run = Runs.get_run!(run_id)
    {run.input_tokens || 0, run.output_tokens || 0}
  end

  defp assert_run_owns_its_usage(run_id, expected) do
    assert columns(run_id) == expected, "run #{run_id} columns"
    assert logged_usage(run_id) == expected, "run #{run_id} log"
  end

  defp held_llm do
    assert_receive {:llm_held, llm}, 5000
    llm
  end

  describe "process reuse" do
    test "successive runs, multi-step or failed, each carry only their own usage", %{account: account} do
      subagent = create_subagent(account, %{max_steps: 2})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

      LLM.set_responses([
        # Run 1: a tool step, then an answer.
        search("c1", u(100, 1)),
        text("one", u(200, 2)),
        # Run 2: two tool steps; max_steps 2 fails it after it has paid.
        search("c2", u(300, 3)),
        search("c3", u(400, 4)),
        # Run 3: one call.
        text("three", u(500, 5))
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)

      {:ok, r1} = SubagentProcess.send_message(pid, "first")
      assert_receive {:completed, %{run_id: ^r1}}, 5000
      {:ok, r2} = SubagentProcess.send_message(pid, "second")
      assert_receive {:error, %{run_id: ^r2}}, 5000
      {:ok, r3} = SubagentProcess.send_message(pid, "third")
      assert_receive {:completed, %{run_id: ^r3}}, 5000

      assert Runs.get_run!(r2).status == "failed"
      assert_run_owns_its_usage(r1, {300, 3})
      assert_run_owns_its_usage(r2, {700, 7})
      assert_run_owns_its_usage(r3, {500, 5})
    end

    test "each run's row, events and usage reports name the subagent's account and Agent", %{account: account, subagent: subagent} do
      test = self()
      Application.put_env(:norns, :limits, __MODULE__.UsageSpy)
      Application.put_env(:norns, __MODULE__.UsageSpy, test)

      on_exit(fn ->
        Application.delete_env(:norns, :limits)
        Application.delete_env(:norns, __MODULE__.UsageSpy)
      end)

      LLM.set_responses([text("a", u(1, 1)), text("b", u(2, 2))])
      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)

      runs =
        for msg <- ["a", "b"] do
          {:ok, id} = SubagentProcess.send_message(pid, msg)
          assert_receive {:completed, %{run_id: ^id}}, 5000
          id
        end

      for id <- runs do
        run = Runs.get_run!(id)
        assert {run.account_id, run.agent_id} == {subagent.account_id, subagent.agent_id}
        assert Enum.all?(Runs.list_events(id), &(&1.account_id == subagent.account_id))
        assert_receive {:usage_reported, %{run_id: ^id, account_id: acc, agent_id: agent}}, 1000
        assert {acc, agent} == {subagent.account_id, subagent.agent_id}
      end
    end
  end

  describe "late results after interruption" do
    test "a superseded run keeps its late usage and the run that replaced it does not get it", %{account: account} do
      subagent = create_subagent(account, %{model_config: %{"input_policy" => "steer"}})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      LLM.set_responses([{:hold, self()}, text("fresh", u(40, 4))])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, conversation_key: "chat")
      {:ok, first} = SubagentProcess.send_message(pid, "one")
      llm = held_llm()
      {:ok, second} = SubagentProcess.send_message(pid, "two")
      assert_receive {:completed, %{run_id: ^second}}, 5000

      send(llm, {:release, text("stale", u(10, 1))})
      Process.sleep(200)

      assert_run_owns_its_usage(first, {10, 1})
      assert_run_owns_its_usage(second, {40, 4})
    end

    test "a cancelled run's late LLM answer never lands on the next run", %{account: account, subagent: subagent} do
      LLM.set_responses([{:hold, self()}, text("next", u(50, 5))])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      {:ok, first} = SubagentProcess.send_message(pid, "one")
      llm = held_llm()
      :ok = SubagentProcess.cancel(pid, first)

      {:ok, second} = SubagentProcess.send_message(pid, "two")
      assert_receive {:completed, %{run_id: ^second}}, 5000
      send(llm, {:release, text("late", u(10, 1))})
      Process.sleep(200)

      assert_run_owns_its_usage(second, {50, 5})
      assert Runs.get_run!(first).status == "failed"
    end

    # Supersede records a call that comes back after the run stopped wanting
    # it (`abandoned_llm`); cancel drops the same call on the floor. The
    # provider was paid either way.
    @tag :open_defect
    test "a cancelled run records the usage of an LLM call that comes back after the cancel", %{account: account, subagent: subagent} do
      LLM.set_responses([{:hold, self()}])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      {:ok, run_id} = SubagentProcess.send_message(pid, "one")
      llm = held_llm()
      :ok = SubagentProcess.cancel(pid, run_id)

      send(llm, {:release, text("late", u(10, 1))})
      Process.sleep(300)

      assert_run_owns_its_usage(run_id, {10, 1})
    end

    # The task-timeout clause hands the error to `handle_llm_error` while the
    # state is still `:awaiting_llm` with the timed-out task pending, so the
    # `{:retry_llm, _}` it schedules matches no clause that acts. The run
    # stays `running` with no timer until the first call answers, if ever.
    @tag :open_defect
    test "an LLM call that times out under retry_last_step is retried", %{account: account} do
      subagent = create_subagent(account, %{model_config: %{"on_failure" => "retry_last_step"}})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      LLM.set_responses([{:hold, self()}, text("retried", u(30, 3))])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      {:ok, run_id} = SubagentProcess.send_message(pid, "one")
      _llm = held_llm()

      send(pid, {:task_timeout, :sys.get_state(pid).pending_llm_task})

      # Backoff for the first retry is 2s.
      assert_receive {:completed, %{run_id: ^run_id}}, 5000
      assert length(LLM.calls()) == 2
    end

    # Once retried, the first call may still finish; its answer then finds no
    # pending task and is ignored, though the provider was paid.
    @tag :open_defect
    test "a timed-out LLM call that answers after its retry is still counted on its run", %{account: account} do
      subagent = create_subagent(account, %{model_config: %{"on_failure" => "retry_last_step"}})
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      LLM.set_responses([{:hold, self()}, text("retried", u(30, 3))])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      {:ok, run_id} = SubagentProcess.send_message(pid, "one")
      llm = held_llm()

      send(pid, {:task_timeout, :sys.get_state(pid).pending_llm_task})
      assert_receive {:completed, %{run_id: ^run_id}}, 5000

      send(llm, {:release, text("late", u(10, 1))})
      Process.sleep(300)

      assert_run_owns_its_usage(run_id, {40, 4})
    end

    test "a timed-out LLM call under on_failure stop fails the run, and its late answer never lands on the next run",
         %{account: account, subagent: subagent} do
      LLM.set_responses([{:hold, self()}, text("next", u(50, 5))])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      {:ok, first} = SubagentProcess.send_message(pid, "one")
      llm = held_llm()
      send(pid, {:task_timeout, :sys.get_state(pid).pending_llm_task})
      assert_receive {:error, %{run_id: ^first}}, 5000

      {:ok, second} = SubagentProcess.send_message(pid, "two")
      assert_receive {:completed, %{run_id: ^second}}, 5000
      send(llm, {:release, text("late", u(10, 1))})
      Process.sleep(200)

      assert_run_owns_its_usage(second, {50, 5})
      assert Runs.get_run!(first).status == "failed"
    end
  end

  describe "replay" do
    test "a run resumed after its process is killed counts each logged call once, and the reused process starts the next run at zero",
         %{account: account, subagent: subagent} do
      LLM.set_responses([search("c1", u(100, 1)), {:hold, self()}, text("after resume", u(300, 3)), text("next", u(7, 7))])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "k")
      _llm = held_llm()
      {:ok, pid} = Registry.lookup(account.id, subagent.id, "k")
      assert columns(run_id) == {100, 1}

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}, 1000

      {:ok, pid2} = Registry.resume_subagent(run_id, subagent.id, account.id, conversation_key: "k")
      assert_receive {:completed, %{run_id: ^run_id}}, 5000
      assert_run_owns_its_usage(run_id, {400, 4})

      # Rebuilding again from the finished log gives the same totals.
      {:ok, rebuilt} = Replay.rebuild_state(run_id, :sys.get_state(pid2))
      assert {rebuilt.input_tokens, rebuilt.output_tokens} == {400, 4}

      {:ok, next} = SubagentProcess.send_message(pid2, "again")
      assert next != run_id
      assert_receive {:completed, %{run_id: ^next}}, 5000
      assert_run_owns_its_usage(next, {7, 7})
    end

    # The call in flight when the process died was paid for by whoever
    # served it. Its answer goes to the dead pid; nothing records it.
    @tag :open_defect
    test "a call in flight when its process dies is recorded when it answers", %{account: account, subagent: subagent} do
      LLM.set_responses([{:hold, self()}, text("after resume", u(300, 3))])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "k")
      llm = held_llm()
      {:ok, pid} = Registry.lookup(account.id, subagent.id, "k")
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}, 1000

      send(llm, {:release, text("orphaned", u(10, 1))})
      Process.sleep(200)
      {:ok, _} = Registry.resume_subagent(run_id, subagent.id, account.id, conversation_key: "k")
      assert_receive {:completed, %{run_id: ^run_id}}, 5000

      assert_run_owns_its_usage(run_id, {310, 4})
    end
  end

  describe "account attribution" do
    # Every caller of Registry passes the account of a record it already
    # scoped, so this is not reachable from the API today. The process
    # trusts its `account_id` option without checking the subagent's.
    @tag :open_defect
    test "a process refuses to start for a subagent its account does not own", %{subagent: subagent} do
      other = create_account()
      Process.flag(:trap_exit, true)

      result =
        try do
          SubagentProcess.start_link(subagent_id: subagent.id, account_id: other.id, conversation_key: "x")
        catch
          :exit, reason -> {:error, reason}
        end

      refute match?({:ok, _}, result)
      assert Runs.list_runs(subagent.id) == []
    end
  end

  describe "idle retention" do
    # A send with no conversation key gets a fresh key, so a fresh process.
    # Nothing ever stops an idle one: it holds its history until the node
    # restarts or the subagent is archived.
    test "baseline: one process per keyless conversation, and every idle one stays alive", %{account: account, subagent: subagent} do
      before = DynamicSupervisor.count_children(Norns.SubagentSupervisor).active

      for i <- 1..5 do
        {:ok, id} = Registry.send_message(account.id, subagent.id, "hi #{i}")
        assert_receive {:completed, %{run_id: ^id}}, 5000
      end

      Process.sleep(100)
      assert DynamicSupervisor.count_children(Norns.SubagentSupervisor).active - before == 5
    end

    test "a process parked on ask_human stays answerable after a quiet period", %{account: account, subagent: subagent} do
      ask = %{
        content: [%{"type" => "tool_use", "id" => "q1", "name" => "ask_human", "input" => %{"question" => "ok?"}}],
        stop_reason: "tool_use",
        usage: u(5, 5)
      }

      LLM.set_responses([ask, text("done", u(6, 6))])
      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "parked")
      assert_receive {:waiting_for_user, _}, 5000

      Process.sleep(500)
      run = Runs.get_run!(run_id)
      assert :ok = Registry.reply_to_human(account.id, run, "yes")
      assert_receive {:completed, %{run_id: ^run_id}}, 5000
      assert_run_owns_its_usage(run_id, {11, 11})
    end
  end

  defmodule UsageSpy do
    @moduledoc false
    def record_usage(call) do
      if pid = Application.get_env(:norns, __MODULE__), do: send(pid, {:usage_reported, call})
      :ok
    end
  end
end
