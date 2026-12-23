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
    test "the question survives a crash and a stale id is still refused", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "First?"), ask("call_q2", "Second?")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "crashy")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000
      assert json_response(reply(conn, run_id, %{"answer" => "a", "tool_call_id" => "call_q1"}), 202)
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2"}}, 5000

      {:ok, pid} = Registry.lookup(account.id, subagent.id, "crashy")
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5000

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
    test "the first question can still be answered without its id, and with it", ctx do
      %{conn: conn, account: account, subagent: subagent} = ctx
      LLM.set_responses([ask("call_q1", "First?")])

      {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "crash-first")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      {:ok, pid} = Registry.lookup(account.id, subagent.id, "crash-first")
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5000

      {:ok, _pid} = Registry.resume_subagent(run_id, subagent.id, account.id, conversation_key: "crash-first")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000

      # Re-parking logs the question again under the same id: still one question.
      assert Runs.question_ids(run_id) == ["call_q1"]

      LLM.set_responses([text("Done.")])
      assert %{"tool_call_id" => "call_q1"} = json_response(reply(conn, run_id, %{"answer" => "yes"}), 202)
      assert_receive {:completed, _}, 5000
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
end
