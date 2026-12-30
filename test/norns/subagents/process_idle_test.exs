defmodule Norns.Subagents.ProcessIdleTest do
  @moduledoc """
  Idle lifecycle (guarantee 7, docs/reliability.md): a process with nothing
  to do hibernates and then stops; parked work, outstanding usage and the
  conversation's history survive; a send racing the stop is served once.
  """
  use Norns.DataCase, async: false

  alias Norns.{Conversations, Runs}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.{LateUsage, Registry}
  alias Norns.Workers.WorkerRegistry
  alias Norns.TestWorker.LLM

  @check 30
  @stop 150

  setup do
    previous = Application.get_env(:norns, SubagentProcess)
    Application.put_env(:norns, SubagentProcess, idle_check_ms: @check, idle_stop_ms: @stop)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:norns, SubagentProcess, previous),
        else: Application.delete_env(:norns, SubagentProcess)
    end)

    account = create_account()
    subagent = create_subagent(account)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, subagent: subagent}
  end

  defp text(t, usage \\ %{input_tokens: 1, output_tokens: 1}),
    do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn", usage: usage}

  defp ask(id), do: %{content: [%{"type" => "tool_use", "id" => id, "name" => "ask_human", "input" => %{"question" => "ok?"}}], stop_reason: "tool_use"}

  defp pid_of(account, subagent, key) do
    {:ok, pid} = Registry.lookup(account.id, subagent.id, key)
    pid
  end

  defp assert_stops(pid, within \\ 2000) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, within
  end

  defp refute_stops(pid, for_ms) do
    ref = Process.monitor(pid)
    refute_receive {:DOWN, ^ref, :process, ^pid, _}, for_ms
    Process.demonitor(ref, [:flush])
  end

  defp delivered?(:ok), do: true
  defp delivered?({:ok, _}), do: true
  defp delivered?(_), do: false

  test "an idle process stops normally, and the conversation's next message carries its history", %{account: account, subagent: subagent} do
    LLM.set_responses([text("first answer"), text("second answer")])

    {:ok, first} = Registry.send_message(account.id, subagent.id, "first question", conversation_key: "c")
    assert_receive {:completed, %{run_id: ^first}}, 5000
    pid = pid_of(account, subagent, "c")
    assert_stops(pid)

    assert Runs.get_run!(first).status == "completed"

    {:ok, second} = Registry.send_message(account.id, subagent.id, "second question", conversation_key: "c")
    assert_receive {:completed, %{run_id: ^second}}, 5000
    refute pid_of(account, subagent, "c") == pid

    said = LLM.calls() |> List.last() |> Map.fetch!(:messages) |> inspect()
    assert said =~ "first question" and said =~ "first answer" and said =~ "second question"
    assert Runs.get_run!(first).conversation_id == Runs.get_run!(second).conversation_id
  end

  test "a process parked on ask_human never stops idle and stays answerable", %{account: account, subagent: subagent} do
    LLM.set_responses([ask("q1"), text("done")])

    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "p")
    assert_receive {:waiting_for_user, _}, 5000
    pid = pid_of(account, subagent, "p")
    refute_stops(pid, @stop * 4)

    assert delivered?(Registry.reply_to_human(account.id, Runs.get_run!(run_id), "yes"))
    assert_receive {:completed, %{run_id: ^run_id}}, 5000
  end

  test "a process sleeping on wait never stops idle and finishes on time", %{account: account, subagent: subagent} do
    LLM.set_responses([
      %{content: [%{"type" => "tool_use", "id" => "w1", "name" => "wait", "input" => %{"seconds" => 1}}], stop_reason: "tool_use"},
      text("woke")
    ])

    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "nap", conversation_key: "w")
    Process.sleep(100)
    pid = pid_of(account, subagent, "w")
    assert SubagentProcess.get_state(pid).status == :waiting_timer
    # The sleep outlasts idle_stop_ms several times over.
    assert_receive {:completed, %{run_id: ^run_id}}, 5000
  end

  describe "late usage across an idle stop" do
    defp late(run_id, reason),
      do: Runs.list_events(run_id) |> Enum.filter(&(&1.event_type == "llm_response" and &1.payload["late"] == reason))

    defp cancelled_with_call_out(account, subagent, key) do
      LLM.set_responses([{:hold, self()}])
      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "one", conversation_key: key)
      assert_receive {:llm_held, llm}, 5000
      pid = pid_of(account, subagent, key)
      :ok = SubagentProcess.cancel(pid, run_id)
      {run_id, pid, llm}
    end

    test "an abandoned call does not hold an idle process, and its late answer is logged once", %{account: account, subagent: subagent} do
      {run_id, pid, llm} = cancelled_with_call_out(account, subagent, "a")
      assert_stops(pid)

      send(llm, {:release, text("late", %{input_tokens: 10, output_tokens: 1})})
      wait_until(fn -> late(run_id, "cancelled") != [] end)
      wait_until(fn -> LateUsage.waiting() == [] end)

      run = Runs.get_run!(run_id)
      assert {run.input_tokens, run.output_tokens} == {10, 1}
      assert [%{payload: %{"content" => "", "tool_calls" => [], "usage" => %{"input_tokens" => 10}}}] = late(run_id, "cancelled")
    end

    test "an answer that reaches the process while it hands off is logged by it, once", %{account: account, subagent: subagent} do
      Application.put_env(:norns, SubagentProcess, idle_check_ms: 60_000, idle_stop_ms: 0)
      {run_id, pid, llm} = cancelled_with_call_out(account, subagent, "h")
      ref = Process.monitor(pid)
      send(pid, :idle_check)
      _ = :sys.get_state(pid)

      # The answer is queued at the registry ahead of the handoff's redirect,
      # so the registry sends it to the process, not to LateUsage.
      registry = Process.whereis(WorkerRegistry)
      :sys.suspend(registry)
      send(llm, {:release, text("late", %{input_tokens: 7, output_tokens: 2})})
      wait_until(fn -> Process.info(registry, :message_queue_len) >= {:message_queue_len, 1} end)
      send(pid, :idle_check)
      wait_until(fn -> Process.info(registry, :message_queue_len) >= {:message_queue_len, 2} end)
      :sys.resume(registry)

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
      assert [_] = late(run_id, "cancelled")
      assert LateUsage.waiting() == []
      run = Runs.get_run!(run_id)
      assert {run.input_tokens, run.output_tokens} == {7, 2}
    end

    test "a handed-off call that never answers is forgotten after wait_ms", %{account: account, subagent: subagent} do
      previous = Application.get_env(:norns, LateUsage)
      Application.put_env(:norns, LateUsage, wait_ms: 0, sweep_ms: 20)
      on_exit(fn -> if previous, do: Application.put_env(:norns, LateUsage, previous), else: Application.delete_env(:norns, LateUsage) end)
      # The sweep was armed with the old interval: one now picks up the new one.
      send(LateUsage, :sweep)

      {run_id, pid, llm} = cancelled_with_call_out(account, subagent, "g")
      assert_stops(pid)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          wait_until(fn -> LateUsage.waiting() == [] end)
          Process.sleep(50)
        end)

      assert log =~ "never answered after its process stopped idle"
      send(llm, {:release, text("too late")})
      Process.sleep(100)
      assert late(run_id, "cancelled") == []
    end

    test "a process that dies with a call out is told apart: its answer is warned about, not handed off", %{account: account, subagent: subagent} do
      LLM.set_responses([{:hold, self()}])
      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "d")
      assert_receive {:llm_held, llm}, 5000
      pid = pid_of(account, subagent, "d")
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(llm, {:release, text("orphan", %{input_tokens: 5, output_tokens: 5})})
          Process.sleep(150)
        end)

      assert log =~ "arrived after its subagent process died"
      assert LateUsage.waiting() == []
      assert Enum.filter(Runs.list_events(run_id), &(&1.payload["late"] != nil)) == []
    end

    test "redirect moves only the caller's own tasks", %{account: account, subagent: subagent} do
      LLM.set_responses([{:hold, self()}])
      {:ok, _} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "o")
      assert_receive {:llm_held, llm}, 5000
      %{pending_llm_task: task_id} = :sys.get_state(pid_of(account, subagent, "o"))
      assert WorkerRegistry.redirect([task_id], self()) == []
      send(llm, {:release, text("fine")})
    end
  end

  test "a message queued behind the idle check is served by the same process", %{account: account, subagent: subagent} do
    # Checks by hand only, and any idle time is long enough to stop.
    Application.put_env(:norns, SubagentProcess, idle_check_ms: 60_000, idle_stop_ms: 0)
    LLM.set_responses([text("one"), text("two")])

    {:ok, first} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "q")
    assert_receive {:completed, %{run_id: ^first}}, 5000
    pid = pid_of(account, subagent, "q")
    send(pid, :idle_check)

    :sys.suspend(pid)
    send(pid, :idle_check)
    caller = Task.async(fn -> Registry.send_message(account.id, subagent.id, "two", conversation_key: "q") end)
    wait_until(fn -> Process.info(pid, :message_queue_len) |> elem(1) >= 2 end)
    :sys.resume(pid)

    {:ok, second} = Task.await(caller)
    assert_receive {:completed, %{run_id: ^second}}, 5000
    assert SubagentProcess.get_state(pid).run_id == second
    assert length(Runs.list_runs(subagent.id)) == 2

    # With nothing queued, the next check stops it.
    ref = Process.monitor(pid)
    send(pid, :idle_check)
    send(pid, :idle_check)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000
  end

  test "a send that meets a process stopping idle is served once, by a new process", %{account: account, subagent: subagent} do
    LLM.set_responses([text("one"), text("two")])

    {:ok, first} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "r")
    assert_receive {:completed, %{run_id: ^first}}, 5000
    pid = pid_of(account, subagent, "r")

    # The call reaches the old process, which then stops `:normal` without
    # serving it: what an idle stop between lookup and call looks like.
    :sys.suspend(pid)
    caller = Task.async(fn -> Registry.send_message(account.id, subagent.id, "two", conversation_key: "r") end)
    wait_until(fn -> Process.info(pid, :message_queue_len) |> elem(1) >= 1 end)
    :sys.terminate(pid, :normal)

    {:ok, second} = Task.await(caller)
    assert_receive {:completed, %{run_id: ^second}}, 5000
    refute pid_of(account, subagent, "r") == pid

    runs = Runs.list_runs(subagent.id)
    assert length(runs) == 2
    assert Enum.count(Runs.list_events(second), &(&1.event_type == "run_started")) == 1

    conversation = Conversations.get_conversation!(Runs.get_run!(second).conversation_id)
    assert Enum.count(conversation.messages, &(&1["role"] == "user" and &1["content"] == "two")) == 1
  end

  test "with idle_stop_ms nil a process hibernates but does not stop", %{account: account, subagent: subagent} do
    Application.put_env(:norns, SubagentProcess, idle_check_ms: @check, idle_stop_ms: nil)
    LLM.set_responses([text("one")])

    {:ok, first} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "h")
    assert_receive {:completed, %{run_id: ^first}}, 5000
    pid = pid_of(account, subagent, "h")

    refute_stops(pid, @stop * 3)
    wait_until(fn -> Process.info(pid, :current_function) == {:current_function, {:erlang, :hibernate, 3}} end)
  end

  describe "compaction across an idle stop" do
    @policy %{"compact_at" => 50, "keep" => 2}

    defp compacting(account, extra \\ %{}) do
      subagent =
        create_subagent(account, Map.merge(%{model_config: %{"mode" => "conversation", "context_strategy" => "none", "context_policy" => @policy}}, extra))

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      subagent
    end

    defp events(run_id, type), do: run_id |> Runs.list_events() |> Enum.filter(&(&1.event_type == type))

    defp search(id, usage),
      do: %{content: [%{"type" => "tool_use", "id" => id, "name" => "web_search", "input" => %{"query" => id}}], stop_reason: "tool_use", usage: usage}

    defp turn(account, subagent, key, message) do
      {:ok, run_id} = Registry.send_message(account.id, subagent.id, message, conversation_key: key)
      assert_receive {:completed, %{run_id: ^run_id}}, 5000
      run_id
    end

    # Live: the process keeps the last call's input count. Evicted: the next
    # process reads it from the conversation. Either way the turn after one
    # over compact_at compacts before its first call.
    for evict? <- [false, true] do
      test "a turn after one over compact_at compacts first (evicted: #{evict?})", %{account: account} do
        evict? = unquote(evict?)
        Application.put_env(:norns, SubagentProcess, idle_check_ms: @check, idle_stop_ms: if(evict?, do: @stop))
        subagent = compacting(account)

        LLM.set_responses([text("one", %{input_tokens: 100, output_tokens: 1}), text("SUMMARY"), text("two")])
        turn(account, subagent, "k", "first")
        pid = pid_of(account, subagent, "k")
        if evict?, do: assert_stops(pid), else: refute_stops(pid, @stop * 2)

        second = turn(account, subagent, "k", "second")
        assert [compacted] = events(second, "context_compacted")
        assert [response] = events(second, "llm_response")
        assert compacted.sequence < response.sequence
      end
    end

    test "after a rollover the old count does not compact the kept history of a fresh process", %{account: account} do
      subagent = compacting(account)

      {:ok, _} =
        Norns.Goals.create_goal(account.id, subagent, %{"title" => "Goal", "target" => "t", "rollover_at" => 60})

      LLM.set_responses([
        text("a1", %{input_tokens: 10, output_tokens: 1}),
        search("s1", %{input_tokens: 10, output_tokens: 1}),
        search("s2", %{input_tokens: 10, output_tokens: 1}),
        text("a2", %{input_tokens: 100, output_tokens: 1}),
        text("a3")
      ])

      turn(account, subagent, "r", "u1")
      # Only the answer reports over compact_at, so nothing compacts mid-run.
      second = turn(account, subagent, "r", "u2")
      assert events(second, "context_compacted") == []
      assert_stops(pid_of(account, subagent, "r"))

      third = turn(account, subagent, "r", "u3")
      assert [_] = events(third, "context_rolled_over")
      assert events(third, "context_compacted") == []
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
