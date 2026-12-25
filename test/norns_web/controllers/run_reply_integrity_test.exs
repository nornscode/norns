defmodule NornsWeb.RunReplyIntegrityTest do
  @moduledoc """
  Reliability guarantee 1 (docs/reliability.md): an explicit reply resolves
  only the question it was meant for. A reply names its run, and may name
  the question (`tool_call_id`); a reply to another run, or to a question
  already answered, is refused and leaves every event log as it was.
  """
  use NornsWeb.ConnCase, async: false

  alias Norns.Runs
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account)
    conn = authenticated_conn(conn, account)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{conn: conn, account: account, subagent: subagent}
  end

  defp ask(id, question) do
    %{
      content: [%{"type" => "tool_use", "id" => id, "name" => "ask_human", "input" => %{"question" => question}}],
      stop_reason: "tool_use"
    }
  end

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  defp events(run_id), do: Runs.list_events(run_id) |> Enum.map(&{&1.sequence, &1.event_type})

  defp reply(conn, run_id, params), do: post(conn, "/api/v2/runs/#{run_id}/reply", params)

  describe "two runs in one conversation" do
    test "a late reply to the first run does not answer the second run's question", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_a", "Delete A?"), text("A done."), ask("call_b", "Delete B?"), text("B done.")])

      {:ok, run_a} = Registry.send_message(account.id, subagent.id, "first", conversation_key: "chat")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_a"}}, 5000
      assert %{"status" => "accepted"} = json_response(reply(conn, run_a, %{"answer" => "yes"}), 202)
      assert_receive {:completed, _}, 5000

      {:ok, run_b} = Registry.send_message(account.id, subagent.id, "second", conversation_key: "chat")
      assert run_b != run_a
      assert_receive {:waiting_for_user, %{tool_call_id: "call_b"}}, 5000

      before_a = events(run_a)
      before_b = events(run_b)

      # The client retries its answer to run A, or answers A from a stale view.
      assert json_response(reply(build_authed(ctx), run_a, %{"answer" => "yes"}), 409)

      assert events(run_a) == before_a
      assert events(run_b) == before_b
      assert Runs.get_run!(run_b).status == "waiting"
      assert Runs.get_run!(run_a).status == "completed"

      # Run B's own question is still open and answerable.
      assert json_response(reply(build_authed(ctx), run_b, %{"answer" => "no", "tool_call_id" => "call_b"}), 202)
      assert_receive {:completed, _}, 5000
    end
  end

  describe "two questions in one run" do
    test "a repeated reply naming the first question does not answer the second", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Step one?"), ask("call_q2", "Step two?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "two-q")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      assert %{"tool_call_id" => "call_q1"} =
               json_response(reply(conn, run_id, %{"answer" => "ok", "tool_call_id" => "call_q1"}), 202)

      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2"}}, 5000
      before = events(run_id)

      conn2 = reply(build_authed(ctx), run_id, %{"answer" => "ok", "tool_call_id" => "call_q1"})
      assert %{"error" => "stale_question", "waiting_for" => %{"tool_call_id" => "call_q2"}} = json_response(conn2, 409)

      assert events(run_id) == before
      assert Runs.get_run!(run_id).status == "waiting"

      assert json_response(reply(build_authed(ctx), run_id, %{"answer" => "fine", "tool_call_id" => "call_q2"}), 202)
      assert_receive {:completed, _}, 5000

      answers =
        Runs.list_events(run_id)
        |> Enum.filter(&(&1.event_type == "tool_result"))
        |> Enum.map(&{&1.payload["tool_call_id"], &1.payload["content"]})

      assert answers == [{"call_q1", "ok"}, {"call_q2", "fine"}]
    end

    # Reproduced on 5857d7f: the repeat came back 202 and answered call_q2.
    test "a retried reply with no question id does not answer the run's next question", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Step one?"), ask("call_q2", "Step two?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "retry")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      assert %{"status" => "accepted", "run_id" => ^run_id, "tool_call_id" => "call_q1"} =
               json_response(reply(conn, run_id, %{"answer" => "yes"}), 202)

      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2"}}, 5000
      before = events(run_id)

      # The client's retry of that same request.
      assert %{
               "error" => "question_required",
               "message" => _,
               "waiting_for" => %{"tool_call_id" => "call_q2", "question" => "Step two?"}
             } = json_response(reply(build_authed(ctx), run_id, %{"answer" => "yes"}), 409)

      assert events(run_id) == before
      assert Runs.get_run!(run_id).status == "waiting"

      assert %{"tool_call_id" => "call_q2"} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "no", "tool_call_id" => "call_q2"}), 202)

      assert_receive {:completed, _}, 5000

      answers =
        Runs.list_events(run_id)
        |> Enum.filter(&(&1.event_type == "tool_result"))
        |> Enum.map(&{&1.payload["tool_call_id"], &1.payload["content"]})

      assert answers == [{"call_q1", "yes"}, {"call_q2", "no"}]
    end

    test "a reply without a question id still answers the run's first question", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Go?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "legacy")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      assert %{"status" => "accepted", "tool_call_id" => "call_q1"} =
               json_response(reply(conn, run_id, %{"answer" => "yes"}), 202)

      assert_receive {:completed, _}, 5000
    end

    test "a reply naming an unknown question is refused", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Go?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "unknown-q")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000
      before = events(run_id)

      assert json_response(reply(conn, run_id, %{"answer" => "yes", "tool_call_id" => "call_nope"}), 409)
      assert events(run_id) == before
    end

    test "a question id that is not a string is refused", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      {:ok, run} = Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "waiting"})
      assert json_response(reply(conn, run.id, %{"answer" => "yes", "tool_call_id" => 5}), 422)
    end
  end

  describe "restart between question and answer" do
    setup :hold_recovery

    test "the question survives a crash and a stale id is still refused", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "First?"), ask("call_q2", "Second?")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "crashy")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000
      assert json_response(reply(conn, run_id, %{"answer" => "a", "tool_call_id" => "call_q1"}), 202)
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2"}}, 5000

      kill_parked(account, subagent, "crashy")

      # Not running: the reply is refused, nothing logged.
      before = events(run_id)
      assert json_response(reply(build_authed(ctx), run_id, %{"answer" => "b", "tool_call_id" => "call_q2"}), 409)
      assert events(run_id) == before

      {:ok, _pid} = Registry.resume_subagent(run_id, subagent.id, account.id, conversation_key: "crashy")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2"}}, 5000

      before = events(run_id)
      assert json_response(reply(build_authed(ctx), run_id, %{"answer" => "a", "tool_call_id" => "call_q1"}), 409)
      assert events(run_id) == before

      # The run's second question still needs its id after the restart.
      assert %{"error" => "question_required"} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "a"}), 409)

      assert events(run_id) == before

      LLM.set_responses([text("Done.")])
      assert json_response(reply(build_authed(ctx), run_id, %{"answer" => "b", "tool_call_id" => "call_q2"}), 202)
      assert_receive {:completed, _}, 5000
      assert Runs.get_run!(run_id).status == "completed"
    end
  end

  describe "restart before the first answer" do
    setup :hold_recovery

    test "the first question can still be answered without its id, and with it", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "First?")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "crash-first")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      kill_parked(account, subagent, "crash-first")

      {:ok, _pid} = Registry.resume_subagent(run_id, subagent.id, account.id, conversation_key: "crash-first")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      # Re-parking logs the question again under the same id: still one question.
      assert Runs.question_ids(run_id) == ["1:call_q1"]

      LLM.set_responses([text("Done.")])
      assert %{"tool_call_id" => "call_q1"} = json_response(reply(conn, run_id, %{"answer" => "yes"}), 202)
      assert_receive {:completed, _}, 5000
    end
  end

  # Review of db5829c: some providers number tool calls per response, so a
  # run's second question can reuse the first one's tool_call_id.
  describe "a tool_call_id reused by a later question" do
    defp park_twice_on_call_1(ctx, key) do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_1", "One?"), ask("call_1", "Two?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: key)
      assert_receive {:waiting_for_user, %{tool_call_id: "call_1", question_id: q1}}, 5000
      assert %{"question_id" => ^q1} = json_response(reply(conn, run_id, %{"answer" => "first"}), 202)
      assert_receive {:waiting_for_user, %{tool_call_id: "call_1", question_id: q2}}, 5000
      assert q1 != q2
      {run_id, q1, q2}
    end

    test "names each question apart, on the run and in the log", ctx do
      {run_id, q1, q2} = park_twice_on_call_1(ctx, "reuse-ids")

      assert %{"data" => %{"waiting_for" => %{"question_id" => ^q2, "tool_call_id" => "call_1"}}} =
               json_response(get(build_authed(ctx), "/api/v2/runs/#{run_id}"), 200)

      assert Enum.sort(Runs.question_ids(run_id)) == Enum.sort([q1, q2])
    end

    test "the reused tool_call_id cannot answer the newer question", ctx do
      {run_id, _q1, q2} = park_twice_on_call_1(ctx, "reuse-stale")
      before = events(run_id)

      assert %{"error" => "question_required", "waiting_for" => %{"question_id" => ^q2}} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "first", "tool_call_id" => "call_1"}), 409)

      assert events(run_id) == before
    end

    test "a retry with no id cannot answer the newer question", ctx do
      {run_id, _q1, q2} = park_twice_on_call_1(ctx, "reuse-retry")
      before = events(run_id)

      assert %{"error" => "question_required", "waiting_for" => %{"question_id" => ^q2}} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "first"}), 409)

      assert events(run_id) == before
    end

    test "the first question's id is stale; the open one's answers", ctx do
      {run_id, q1, q2} = park_twice_on_call_1(ctx, "reuse-qid")
      before = events(run_id)

      assert %{"error" => "stale_question"} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "x", "question_id" => q1}), 409)

      assert events(run_id) == before

      assert %{"question_id" => ^q2, "tool_call_id" => "call_1"} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "second", "question_id" => q2}), 202)

      assert_receive {:completed, _}, 5000
    end

    test "the identity survives a restart, and the reused id still fails closed", ctx do
      hold_recovery(ctx)
      {run_id, q1, q2} = park_twice_on_call_1(ctx, "reuse-crash")
      %{account: account, subagent: subagent} = ctx

      kill_parked(account, subagent, "reuse-crash")

      {:ok, _pid} = Registry.resume_subagent(run_id, subagent.id, account.id, conversation_key: "reuse-crash")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_1", question_id: ^q2}}, 5000
      before = events(run_id)

      for params <- [%{"answer" => "x"}, %{"answer" => "x", "tool_call_id" => "call_1"}, %{"answer" => "x", "question_id" => q1}] do
        assert json_response(reply(build_authed(ctx), run_id, params), 409)
      end

      assert events(run_id) == before

      assert %{"question_id" => ^q2} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "second", "question_id" => q2}), 202)

      assert_receive {:completed, _}, 5000
    end
  end

  # Review of 6b38a28: a question the log refused was broadcast and parked on
  # anyway, and the first question's id, still logged once, answered it.
  describe "a question the log refuses" do
    test "is never asked, and a stale reply cannot answer it", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_1", "One?"), ask("call_1", ["Delete everything?"]), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "refused")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_1", question_id: q1}}, 5000
      assert json_response(reply(conn, run_id, %{"answer" => "yes"}), 202)

      assert_receive {:error, %{run_id: ^run_id}}, 5000
      refute_received {:waiting_for_user, _}

      run = Runs.get_run!(run_id)
      assert run.status == "failed"
      assert run.failure_metadata["error_code"] == "question_not_recorded"
      assert Runs.pending_question(run) == nil
      assert Runs.question_ids(run_id) == [q1]

      before = events(run_id)

      for ref <- [%{}, %{"tool_call_id" => "call_1"}, %{"question_id" => q1}, %{"question_id" => "2:call_1"}] do
        assert json_response(reply(build_authed(ctx), run_id, Map.put(ref, "answer", "yes")), 409)
      end

      assert events(run_id) == before

      # The unasked call is settled as an error, never with the stale answer.
      assert [{"yes", false}, {_, true}] =
               for(%{event_type: "tool_result", payload: p} <- Runs.list_events(run_id), do: {p["content"], p["is_error"]})

      # The conversation is not stuck: its next run can ask and be answered.
      LLM.set_responses([ask("call_1", "Again?"), text("Done.")])
      {:ok, next_id} = Registry.send_message(account.id, subagent.id, "again", conversation_key: "refused")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_1", run_id: ^next_id}}, 5000
      assert json_response(reply(build_authed(ctx), next_id, %{"answer" => "ok", "tool_call_id" => "call_1"}), 202)
      assert_receive {:completed, _}, 5000
    end

    test "is not asked by a resumed run either", ctx do
      %{account: account, subagent: subagent} = ctx
      {:ok, conversation} = Norns.Conversations.find_or_create_conversation(subagent.id, account.id, "refused-resume")

      {:ok, run} =
        Runs.create_run(%{
          subagent_id: subagent.id,
          account_id: account.id,
          conversation_id: conversation.id,
          trigger_type: "message",
          input: %{"user_message" => "go"},
          status: "waiting"
        })

      call = %{"id" => "call_1", "name" => "ask_human", "arguments" => %{"question" => ["Delete everything?"]}}

      {:ok, _} =
        Runs.append_event(run, %{event_type: "llm_response", payload: %{"step" => 1, "content" => "", "finish_reason" => "tool_call", "tool_calls" => [call]}})

      {:ok, _pid} = Registry.resume_subagent(run.id, subagent.id, account.id, conversation_key: "refused-resume")
      assert_receive {:error, %{}}, 5000
      refute_received {:waiting_for_user, _}
      assert Runs.get_run!(run.id).status == "failed"
      assert Runs.question_ids(run.id) == []
    end
  end

  describe "a tool_call_id whose one logged question is not the open one" do
    test "is refused", ctx do
      {run_id, _q1, q2} = park_twice_on_call_1(ctx, "log-mismatch")

      # Leave only the first question in the log.
      Runs.list_events(run_id)
      |> Enum.filter(&(&1.event_type == "waiting_for_user" and &1.payload["step"] == 2))
      |> Enum.each(&Norns.Repo.delete!/1)

      before = events(run_id)

      assert %{"error" => "question_required", "waiting_for" => %{"question_id" => ^q2}} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "x", "tool_call_id" => "call_1"}), 409)

      assert events(run_id) == before
    end
  end

  describe "malformed question ids" do
    test "are refused, not taken as left out", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Go?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "malformed")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000
      run = Runs.get_run!(run_id)
      before = events(run_id)

      for opts <- [[tool_call_id: 123], [tool_call_id: ""], [question_id: 123], [question_id: ""], [question_id: %{}]] do
        assert {:error, {:invalid_question_id, _}} = Registry.answer_question(account.id, run, "yes", opts)
        assert {:error, {:invalid_question_id, _}} = Registry.reply_to_human(account.id, run, "yes", opts)
      end

      for params <- [%{"tool_call_id" => 123}, %{"tool_call_id" => ""}, %{"question_id" => 5}, %{"question_id" => ""}] do
        assert json_response(reply(conn, run_id, Map.put(params, "answer", "yes")), 422)
      end

      assert events(run_id) == before
      assert Runs.get_run!(run_id).status == "waiting"
    end
  end

  describe "a refusal's waiting_for" do
    test "is the question the refusing process holds, not a later read", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Go?"), ask("call_q2", "Really?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "snapshot")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000
      assert json_response(reply(conn, run_id, %{"answer" => "yes"}), 202)
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2", question_id: q2}}, 5000

      # The log moves on between the refusal and any reread: here a newer
      # question is logged behind the process's back.
      run = Runs.get_run!(run_id)

      {:ok, _} =
        Runs.append_event(run, %{
          event_type: "waiting_for_user",
          source: "system",
          payload: %{"tool_call_id" => "call_q9", "question" => "Newer?", "step" => 9}
        })

      assert %{"error" => "question_required", "waiting_for" => %{"question_id" => ^q2, "tool_call_id" => "call_q2", "question" => "Really?"}} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "yes"}), 409)

      assert %{"error" => "stale_question", "waiting_for" => %{"question_id" => ^q2}} =
               json_response(reply(build_authed(ctx), run_id, %{"answer" => "yes", "question_id" => "1:call_q1"}), 409)
    end
  end

  describe "ordinary conversational replies" do
    test "a plain message into a parked conversation still answers it, second question too", ctx do
      %{account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Go?"), ask("call_q2", "Sure?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "chatty")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      assert {:ok, ^run_id} = Registry.send_message(account.id, subagent.id, "yes", conversation_key: "chatty")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2"}}, 5000
      assert {:ok, ^run_id} = Registry.send_message(account.id, subagent.id, "yes", conversation_key: "chatty")
      assert_receive {:completed, _}, 5000
    end

    test "a scheduled message, a child notice or a launch cannot answer it", ctx do
      %{account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "Approve?"), text("Done.")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "guarded")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000
      before = events(run_id)

      for opts <- [[trigger_type: "schedule"], [trigger_type: "event"], [trigger_type: "child"], [parent_run_id: run_id, depth: 1]] do
        assert {:error, :busy} =
                 Registry.send_message(account.id, subagent.id, "yes", [conversation_key: "guarded"] ++ opts)
      end

      assert events(run_id) == before
      assert Runs.get_run!(run_id).status == "waiting"
    end
  end

  # A fresh conn with the setup conn's key: the key's token is shown once.
  defp build_authed(%{conn: conn}) do
    Enum.reduce(conn.req_headers, build_conn(), fn {k, v}, acc -> Plug.Conn.put_req_header(acc, k, v) end)
  end

  # The tests that restart a process by hand. The recovery watcher would
  # restart it first, within 0 ms under the test config, and the reply
  # meant for the gap would land, or the manual resume would find the
  # process already started. ProcessDeathTest covers recovery doing the
  # restart ("a recovered run takes an answer naming its question").
  defp hold_recovery(_ctx) do
    saved = Application.get_env(:norns, Norns.Subagents.Recovery, [])
    Application.put_env(:norns, Norns.Subagents.Recovery, Keyword.put(saved, :backoff_ms, [600_000]))
    on_exit(fn -> Application.put_env(:norns, Norns.Subagents.Recovery, saved) end)
    :ok
  end

  # Kill a process parked on its question. The `waiting_for_user` broadcast
  # goes out before the row turns "waiting"; a call returns only once that
  # callback has finished, so the kill never lands mid-query, where it would
  # take the sandbox's shared connection down with it.
  defp kill_parked(account, subagent, key) do
    {:ok, pid} = Registry.lookup(account.id, subagent.id, key)
    assert Norns.Subagents.Process.get_state(pid).status == :waiting
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5000
  end
end
