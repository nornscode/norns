defmodule Norns.Subagents.ProcessTest do
  use Norns.DataCase, async: false

  alias Norns.{Subagents, Conversations, Runs}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM
  alias Norns.Workers.TaskQueue

  setup do
    account = create_account()
    subagent = create_subagent(account)

    %{account: account, subagent: subagent}
  end

  defp subscribe_and_send(pid, subagent_id, content) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent_id}")
    SubagentProcess.send_message(pid, content)
  end

  defp wait_for(event, timeout \\ 5000) do
    receive do
      {^event, payload} -> payload
    after
      timeout -> flunk("Did not receive #{event} within #{timeout}ms")
    end
  end

  defp collect_events_until(terminal_event, timeout \\ 5000, acc \\ []) do
    receive do
      {^terminal_event, _payload} = event -> Enum.reverse([event | acc])
      {_type, _payload} = event -> collect_events_until(terminal_event, timeout, [event | acc])
    after
      timeout -> flunk("Did not receive #{terminal_event} within #{timeout}ms")
    end
  end

  describe "the model string" do
    # Issue #4: core resolved `-latest` aliases against a map of its own
    # before dispatching, so a stale map sent the worker a retired model and
    # the provider 404'd. Core has no business knowing model names — the
    # worker's client is the component with the current map. The def's
    # string goes on the wire exactly as written.
    test "reaches the worker exactly as the def wrote it", %{account: account} do
      subagent = create_subagent(account, %{model: "claude-sonnet-4-latest"})

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.list_runs(subagent.id) |> hd()

      request =
        Runs.list_events(run.id)
        |> Enum.find(&(&1.event_type == "llm_request"))

      assert request.payload["model"] == "claude-sonnet-4-latest"
    end
  end

  describe "simple end_turn flow" do
    test "processes a message and completes", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [%{"type" => "text", "text" => "Hello! I can help with that."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Hello agent")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)
      assert state.status == :idle
      assert state.step == 1

      assert state.run_id != nil
      run = Runs.get_run!(state.run_id)
      assert run.status == "completed"
      assert run.output == "Hello! I can help with that."

      events = Runs.list_events(run.id)
      event_types = Enum.map(events, & &1.event_type)

      assert "run_started" in event_types
      assert "llm_request" in event_types
      assert "llm_response" in event_types
      assert "run_completed" in event_types
    end

    test "a turn cut off at the output limit completes, and says so", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "Here is the first half of the fi"}], stop_reason: "max_tokens"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "write the file")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      # Failing would throw away a turn the user can see and use.
      assert run.status == "completed"
      assert run.output == "Here is the first half of the fi"

      # How a client knows to warn that it was cut off.
      response = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_response"))
      assert response.payload["finish_reason"] == "length"
    end

    test "the llm_response event keeps the worker's cache-read count", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [%{"type" => "text", "text" => "Hi."}],
          stop_reason: "end_turn",
          usage: %{input_tokens: 4_000, output_tokens: 5, cache_read_tokens: 3_600}
        }
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      response = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_response"))
      assert response.payload["usage"] == %{"input_tokens" => 4_000, "output_tokens" => 5, "cache_read_tokens" => 3_600}
      assert run.input_tokens == 4_000
    end

    test "a run's token counts are its own, not the conversation's so far", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "One."}], stop_reason: "end_turn", usage: %{input_tokens: 4_000, output_tokens: 5}},
        %{content: [%{"type" => "text", "text" => "Two."}], stop_reason: "end_turn", usage: %{input_tokens: 4_100, output_tokens: 7}}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)
      first = Runs.get_run!(SubagentProcess.get_state(pid).run_id)

      SubagentProcess.send_message(pid, "again")
      wait_for(:completed)
      second = Runs.get_run!(SubagentProcess.get_state(pid).run_id)

      assert first.id != second.id
      assert {first.input_tokens, first.output_tokens} == {4_000, 5}
      assert {second.input_tokens, second.output_tokens} == {4_100, 7}
    end

    test "the llm_response event keeps cache writes and the model that served the call", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [%{"type" => "text", "text" => "Hi."}],
          stop_reason: "end_turn",
          model: "claude-sonnet-5-20260801",
          usage: %{input_tokens: 4_000, output_tokens: 5, cache_write_tokens: 3_600}
        }
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      response = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_response"))
      assert response.payload["usage"] == %{"input_tokens" => 4_000, "output_tokens" => 5, "cache_write_tokens" => 3_600}
      assert response.payload["model"] == "claude-sonnet-5-20260801"
    end

    test "the llm_response event names the def's model when the worker reports none", %{account: account, subagent: subagent} do
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "Hi."}], stop_reason: "end_turn"}])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      response = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_response"))
      assert response.payload["model"] == subagent.model
    end

    test "conversation persists messages across runs", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "first"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "second"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)

      subscribe_and_send(pid, subagent.id, "first message")
      wait_for(:completed)

      SubagentProcess.send_message(pid, "second message")
      wait_for(:completed)

      [first_call, second_call] = LLM.calls()
      assert first_call.messages == [%{"role" => "user", "content" => "first message"}]
      # Second run includes conversation history
      assert length(second_call.messages) == 3
      assert List.last(second_call.messages) == %{"role" => "user", "content" => "second message"}
    end
  end

  describe "LLM retry" do
    test "retry_last_step retries a transient LLM failure and completes", %{account: account} do
      subagent = create_subagent(account, %{model_config: %{"on_failure" => "retry_last_step"}})

      LLM.set_responses([
        {:error, "worker disconnected"},
        %{content: [%{"type" => "text", "text" => "Recovered."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Hi")

      assert %{output: "Recovered."} = wait_for(:completed, 5000)
      run = hd(Runs.list_runs(subagent.id))
      assert run.status == "completed"
      assert Enum.any?(Runs.list_events(run.id), &(&1.event_type == "retry"))
    end
  end

  describe "wait" do
    for seconds <- [0.2, "1s", -5, "soon", nil] do
      test "survives a malformed seconds argument: #{inspect(seconds)}", %{account: account, subagent: subagent} do
        LLM.set_responses([
          %{
            content: [%{"type" => "tool_use", "id" => "call_wait", "name" => "wait", "input" => %{"seconds" => unquote(seconds)}}],
            stop_reason: "tool_use"
          },
          %{content: [%{"type" => "text", "text" => "Woke."}], stop_reason: "end_turn"}
        ])

        {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
        Elixir.Process.unlink(pid)
        ref = Elixir.Process.monitor(pid)
        subscribe_and_send(pid, subagent.id, "nap")

        assert %{output: "Woke."} = wait_for(:completed, 3000)
        refute_received {:DOWN, ^ref, _, _, _}
      end
    end

    # Past `send_after`'s 2^32 - 1 ms limit, which raised before the clamp.
    for seconds <- [10_000_000_000, 1.0e20, "99999999999"] do
      test "clamps an oversized seconds argument: #{inspect(seconds)}", %{account: account, subagent: subagent} do
        LLM.set_responses([
          %{
            content: [%{"type" => "tool_use", "id" => "call_wait", "name" => "wait", "input" => %{"seconds" => unquote(seconds)}}],
            stop_reason: "tool_use"
          }
        ])

        {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
        Elixir.Process.unlink(pid)
        ref = Elixir.Process.monitor(pid)
        subscribe_and_send(pid, subagent.id, "nap")

        assert %{seconds: 4_294_967} = wait_for(:waiting_timer, 3000)
        refute_receive {:DOWN, ^ref, _, _, _}, 100
        assert %{status: :waiting_timer} = SubagentProcess.get_state(pid)
        GenServer.stop(pid)
      end
    end
  end

  describe "wait with ask_human in the same turn" do
    # A reminder subagent asked for both at once and the question went out
    # straight away, eight hours early (run 1571, 2026-12-09).
    test "waits first, then asks", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_wait", "name" => "wait", "input" => %{"seconds" => 1}},
            %{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => "Did you?"}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "Done."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "remind me")

      assert %{seconds: 1} = wait_for(:waiting_timer, 3000)
      refute_received {:waiting_for_user, _}
      assert %{question: "Did you?"} = wait_for(:waiting_for_user, 3000)

      assert :ok = SubagentProcess.reply_to_human(pid, "yes")
      assert %{output: "Done."} = wait_for(:completed, 3000)
    end
  end

  describe "tool use flow" do
    test "executes tool calls and continues LLM loop", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_1",
              "name" => "web_search",
              "input" => %{"query" => "elixir programming"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [%{"type" => "text", "text" => "Based on my search, Elixir is great!"}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} =
        SubagentProcess.start_link(
          subagent_id: subagent.id,
          account_id: account.id
        )

      subscribe_and_send(pid, subagent.id, "Tell me about Elixir")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)
      assert state.status == :idle
      assert state.step == 2

      run = Runs.get_run!(state.run_id)
      assert run.status == "completed"

      events = Runs.list_events(run.id)
      event_types = Enum.map(events, & &1.event_type)

      assert "tool_call" in event_types
      assert "tool_result" in event_types
      assert Enum.count(event_types, &(&1 == "llm_request")) == 2
    end
  end

  describe "ask_human / human-in-the-loop" do
    defp ask_human_response(question, id \\ "call_ask") do
      %{
        content: [
          %{"type" => "tool_use", "id" => id, "name" => "ask_human", "input" => %{"question" => question}}
        ],
        stop_reason: "tool_use"
      }
    end

    test "parks in :waiting and broadcasts the question", %{account: account, subagent: subagent} do
      LLM.set_responses([ask_human_response("Book the 7pm show?")])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Buy me tickets")

      payload = wait_for(:waiting_for_user)
      assert payload.question == "Book the 7pm show?"
      assert payload.tool_call_id == "call_ask"

      state = SubagentProcess.get_state(pid)
      assert state.status == :waiting

      run = Runs.get_run!(state.run_id)
      event_types = Enum.map(Runs.list_events(run.id), & &1.event_type)
      assert "waiting_for_user" in event_types

      # Polling clients can tell "working" from "waiting on you".
      assert run.status == "waiting"
      assert %{"question" => "Book the 7pm show?", "tool_call_id" => "call_ask"} =
               Runs.pending_question(run)
    end

    test "a reply resumes the run and feeds the answer back to the LLM", %{account: account, subagent: subagent} do
      LLM.set_responses([
        ask_human_response("Book the 7pm show?"),
        %{content: [%{"type" => "text", "text" => "Booked."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Buy me tickets")
      wait_for(:waiting_for_user)

      assert :ok = SubagentProcess.reply_to_human(pid, "yes, go ahead")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)
      assert state.status == :idle

      run = Runs.get_run!(state.run_id)
      assert run.status == "completed"
      assert Runs.pending_question(run) == nil

      events = Runs.list_events(run.id)

      answer =
        Enum.find(events, fn e ->
          e.event_type == "tool_result" and e.payload["name"] == "ask_human"
        end)

      assert answer.payload["content"] == "yes, go ahead"
      assert answer.payload["tool_call_id"] == "call_ask"

      # The LLM ran again after the answer arrived.
      assert Enum.count(events, &(&1.event_type == "llm_request")) == 2
    end

    test "a normal message to a parked agent is treated as the answer", %{account: account, subagent: subagent} do
      LLM.set_responses([
        ask_human_response("Book the 7pm show?"),
        %{content: [%{"type" => "text", "text" => "Booked."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Buy me tickets")
      wait_for(:waiting_for_user)

      # A conversational client just replies — no separate endpoint, no :busy.
      assert {:ok, _run_id} = SubagentProcess.send_message(pid, "yes, the 7pm one")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)
      run = Runs.get_run!(state.run_id)
      assert run.status == "completed"

      answer =
        Runs.list_events(run.id)
        |> Enum.find(&(&1.event_type == "tool_result" and &1.payload["name"] == "ask_human"))

      assert answer.payload["content"] == "yes, the 7pm one"
    end

    test "a sub-agent launch into a parked agent is refused, not taken as the answer", %{account: account, subagent: subagent} do
      LLM.set_responses([
        ask_human_response("Allow bash `rm -rf build`?"),
        %{content: [%{"type" => "text", "text" => "Cleaned."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Clean the build")
      wait_for(:waiting_for_user)

      # A parent's instructions are not the user's permission.
      assert {:error, :busy} = SubagentProcess.send_message(pid, "yes, go ahead", parent_run_id: 123_456, depth: 1)

      state = SubagentProcess.get_state(pid)
      assert state.status == :waiting
      run = Runs.get_run!(state.run_id)
      assert %{"question" => "Allow bash `rm -rf build`?"} = Runs.pending_question(run)
      refute Enum.any?(Runs.list_events(run.id), &(&1.event_type == "tool_result" and &1.payload["name"] == "ask_human"))

      # The human's own reply still lands as the answer.
      assert {:ok, _run_id} = SubagentProcess.send_message(pid, "yes")
      wait_for(:completed)

      answer =
        Runs.list_events(run.id)
        |> Enum.find(&(&1.event_type == "tool_result" and &1.payload["name"] == "ask_human"))

      assert answer.payload["content"] == "yes"
    end

    test "replying to an agent that is not waiting is rejected", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "Done."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Hello")
      wait_for(:completed)

      assert {:error, :not_waiting} = SubagentProcess.reply_to_human(pid, "unsolicited")
    end

    test "other tool results are held and delivered alongside the answer", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_search", "name" => "web_search", "input" => %{"query" => "shows"}},
            %{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => "Which one?"}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "Booked."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Find and book a show")

      wait_for(:waiting_for_user)
      assert :ok = SubagentProcess.reply_to_human(pid, "the 7pm one")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)
      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)

      result_ids =
        events
        |> Enum.filter(&(&1.event_type == "tool_result"))
        |> Enum.map(& &1.payload["tool_call_id"])

      assert "call_search" in result_ids
      assert "call_ask" in result_ids
    end
  end

  describe "agent_def refresh" do
    test "picks up a model change from a REST update mid-run, without a restart", %{
      account: account,
      subagent: subagent
    } do
      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_1",
              "name" => "web_search",
              "input" => %{"query" => "elixir programming"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [%{"type" => "text", "text" => "Based on my search, Elixir is great!"}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} =
        SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, test_pid: self())

      subscribe_and_send(pid, subagent.id, "Tell me about Elixir")

      # Give the update time to land in the DB before the process dispatches
      # its second (post-tool-call) LLM request.
      assert_receive {:runtime_hook, :after_tool_call_persisted, _payload}, 1_000
      {:ok, _subagent} = Subagents.update_subagent(subagent, %{model: "claude-updated-model"})

      wait_for(:completed)

      calls = LLM.calls()
      assert Enum.map(calls, & &1.model) == [subagent.model, "claude-updated-model"]
    end
  end

  describe "sliding window context strategy" do
    test "keeps tool_use/tool_result pairs atomic when trimming", %{account: account} do
      subagent = create_subagent(account, %{model_config: %{"context_window" => 1}})

      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "a"}}
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_2", "name" => "web_search", "input" => %{"query" => "b"}}
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [%{"type" => "text", "text" => "Done."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Search twice")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)
      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)

      llm_requests =
        events
        |> Enum.filter(&(&1.event_type == "llm_request"))
        |> Enum.sort_by(& &1.payload["step"])

      # Step 3's request is built from a 5-message history (user, assistant+tool_use,
      # tool_result, assistant+tool_use, tool_result) with context_window=1 — a naive
      # tail-slice would start on the second tool_result and orphan it. The window
      # backs up to the pair, so two messages go out, not one, plus the task
      # ("Search twice"), which the window keeps at the front.
      third_request = Enum.at(llm_requests, 2)
      assert third_request.payload["message_count"] == 3

      # Only the first request logs its messages; what the model saw on step 3
      # is what the worker was sent, in the provider's shape.
      [_, _, third_call] = LLM.calls()
      [task, second | _] = third_call.messages
      assert (task["role"] || task[:role]) == "user"
      assert (second["role"] || second[:role]) == "assistant"

      blocks = Enum.flat_map(third_call.messages, fn msg -> List.wrap(msg["content"] || msg[:content]) end)
      tool_use_ids = for %{"type" => "tool_use"} = block <- blocks, do: block["id"]
      tool_result_ids = for %{"type" => "tool_result"} = block <- blocks, do: block["tool_use_id"]

      assert tool_result_ids == ["call_2"]
      assert Enum.all?(tool_result_ids, &(&1 in tool_use_ids))
    end

    test "drops in chunks, so a step is sent what the last step was and more", %{account: account} do
      subagent = create_subagent(account, %{model_config: %{"context_window" => 4}})

      search = fn id ->
        %{
          content: [%{"type" => "tool_use", "id" => id, "name" => "web_search", "input" => %{"query" => id}}],
          stop_reason: "tool_use"
        }
      end

      LLM.set_responses([
        search.("call_1"),
        search.("call_2"),
        search.("call_3"),
        %{content: [%{"type" => "text", "text" => "Done."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Search three times")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)

      counts =
        Runs.list_events(state.run_id)
        |> Enum.filter(&(&1.event_type == "llm_request"))
        |> Enum.sort_by(& &1.payload["step"])
        |> Enum.map(& &1.payload["message_count"])

      # The history is 1, 3, 5 then 7 messages long. One over the window drops
      # nothing, so step 3 still opens on the user's message and a prompt
      # cache reads steps 1 and 2 back. Three over drops half a window, which
      # lands on a tool result and backs up to its call: the one message that
      # goes is the task, which the window keeps at the front.
      assert counts == [1, 3, 5, 7]

      [_, second, third, fourth] = LLM.calls()
      role = fn msg -> msg["role"] || msg[:role] end
      assert Enum.map(third.messages, role) |> Enum.take(3) == Enum.map(second.messages, role)
      assert role.(hd(third.messages)) == "user"
      assert role.(hd(fourth.messages)) == "user"
      assert Enum.map(fourth.messages, role) |> Enum.take(5) == Enum.map(third.messages, role)
    end
  end

  describe "empty final output fallback" do
    test "falls back to the last non-empty assistant content", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [
            %{"type" => "text", "text" => "Here's what I found: Elixir is great."},
            %{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "elixir"}}
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [%{"type" => "text", "text" => ""}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "Tell me about Elixir")
      wait_for(:completed)

      state = SubagentProcess.get_state(pid)
      run = Runs.get_run!(state.run_id)

      assert run.status == "completed"
      assert run.output == "Here's what I found: Elixir is great."
    end
  end

  describe "max steps" do
    test "stops when max_steps exceeded", %{account: account, subagent: subagent} do
      responses =
        for i <- 1..5 do
          %{
            content: [
              %{
                "type" => "tool_use",
                "id" => "call_#{i}",
                "name" => "web_search",
                "input" => %{"query" => "query #{i}"}
              }
            ],
            stop_reason: "tool_use"
          }
        end

      LLM.set_responses(responses)

      {:ok, pid} =
        SubagentProcess.start_link(
          subagent_id: subagent.id,
          account_id: account.id,
          max_steps: 3
        )

      subscribe_and_send(pid, subagent.id, "Loop forever")
      wait_for(:error)

      state = SubagentProcess.get_state(pid)
      assert state.status == :idle

      run = Runs.get_run!(state.run_id)
      assert run.status == "failed"

      events = Runs.list_events(run.id)
      error_event = Enum.find(events, &(&1.event_type == "run_failed"))
      assert error_event.payload["error"] =~ "Max steps"
      assert error_event.payload["error_class"] == "internal"
      assert error_event.payload["retry_decision"] == "terminal"
    end
  end

  describe "PubSub broadcasting" do
    test "broadcasts events during execution", %{account: account, subagent: subagent} do
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

      LLM.set_responses([
        %{
          content: [%{"type" => "text", "text" => "Done!"}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      SubagentProcess.send_message(pid, "Hi")

      # Collect all events until completion
      events = collect_events_until(:completed)

      event_types = Enum.map(events, fn {type, _} -> type end)
      assert :agent_started in event_types
      assert :llm_response in event_types
      assert :completed in event_types
    end
  end

  describe "conversation mode" do
    test "persists context across runs and links runs to the conversation", %{account: account} do
      subagent =
        create_subagent(account, %{
          model_config: %{"mode" => "conversation", "context_window" => 20}
        })

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "First reply"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "Second reply"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} =
        SubagentProcess.start_link(
          subagent_id: subagent.id,
          account_id: account.id,
          conversation_key: "slack:C123"
        )

      subscribe_and_send(pid, subagent.id, "first message")
      wait_for(:completed)
      first_run_id = SubagentProcess.get_state(pid).run_id

      SubagentProcess.send_message(pid, "second message")
      wait_for(:completed)
      second_run_id = SubagentProcess.get_state(pid).run_id

      conversation = Conversations.get_conversation_by_subagent_key!(subagent.id, "slack:C123")
      assert conversation.message_count == 4
      assert length(conversation.messages) == 4

      # Each turn carries the run that produced it, so a client can draw the
      # same run boundaries whether or not it watched them happen.
      assert Enum.map(conversation.messages, & &1["run_id"]) ==
               [first_run_id, first_run_id, second_run_id, second_run_id]

      first_run = Runs.get_run!(first_run_id)
      second_run = Runs.get_run!(second_run_id)

      assert first_run.conversation_id == conversation.id
      assert second_run.conversation_id == conversation.id

      [first_call, second_call] = LLM.calls()
      assert length(first_call.messages) == 1
      assert length(second_call.messages) == 3
      assert Enum.at(second_call.messages, 0)["content"] == "first message"
      assert Enum.at(second_call.messages, 2)["content"] == "second message"
    end

    test "preserves tool_calls/tool_call_id when a later turn reloads from the DB", %{
      account: account,
      subagent: subagent
    } do
      subagent =
        create_subagent(account, %{
          model_config: %{"mode" => "conversation", "context_window" => 20},
          name: subagent.name <> "-tools"
        })

      conversation_key = "slack:C-tools"

      # Turn 1: a tool-using exchange. Messages stay in-memory (atom-keyed)
      # and are persisted to the conversation on completion.
      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "elixir"}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "Found it."}], stop_reason: "end_turn"}
      ])

      {:ok, pid1} =
        SubagentProcess.start_link(
          subagent_id: subagent.id,
          account_id: account.id,
          conversation_key: conversation_key
        )

      subscribe_and_send(pid1, subagent.id, "search for elixir")
      wait_for(:completed)

      # Stop the process so turn 2 starts fresh and must reload the
      # conversation history from Postgres (the path that stripped tool ids).
      :ok = GenServer.stop(pid1)
      wait_until_deregistered(account.id, subagent.id, conversation_key)

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "Second reply"}], stop_reason: "end_turn"}
      ])

      {:ok, pid2} =
        SubagentProcess.start_link(
          subagent_id: subagent.id,
          account_id: account.id,
          conversation_key: conversation_key
        )

      subscribe_and_send(pid2, subagent.id, "and now summarize")
      wait_for(:completed)

      second_run_id = SubagentProcess.get_state(pid2).run_id
      run = Runs.get_run!(second_run_id)

      # The neutral message history dispatched on turn 2 (reloaded from the DB)
      # must still pair the assistant tool_use with its tool result.
      llm_request =
        run.id
        |> Runs.list_events()
        |> Enum.find(&(&1.event_type == "llm_request"))

      messages = llm_request.payload["messages"]

      assistant_with_tools =
        Enum.find(messages, fn m -> m["role"] == "assistant" and m["tool_calls"] not in [nil, []] end)

      assert assistant_with_tools, "expected reloaded assistant message to retain tool_calls"
      assert hd(assistant_with_tools["tool_calls"])["id"] == "call_1"

      tool_message = Enum.find(messages, &(&1["role"] == "tool"))
      assert tool_message, "expected reloaded tool result message to be present"
      assert tool_message["tool_call_id"] == "call_1"
    end
  end

  # Run 2467: a scheduled run called a tool of the owner's laptop, which was
  # asleep. Nothing had run, but the whole run failed.
  describe "a tool call no worker takes" do
    setup do
      account = create_account()
      %{account: account, subagent: create_subagent(account)}
    end

    test "goes back to the model as an error when the timer fires, and the run finishes", ctx do
      %{account: account, subagent: subagent} = ctx

      LLM.set_responses([
        %{
          content: [%{"type" => "tool_use", "id" => "call_1", "name" => "laptop_photos", "input" => %{}}],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "The laptop is away."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "photos")
      wait_for(:tool_call)
      assert SubagentProcess.get_state(pid).status == :awaiting_tools
      assert [%{tool_name: "laptop_photos"}] = TaskQueue.peek(account.id)

      send(pid, {:task_timeout, :tools})
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      assert run.status == "completed"
      assert run.output == "The laptop is away."

      result = run.id |> Runs.list_events() |> Enum.find(&(&1.event_type == "tool_result"))
      assert result.payload["is_error"]
      assert result.payload["content"] =~ "No connected worker offers laptop_photos"

      # The laptop waking later must not carry it out.
      assert [] = TaskQueue.peek(account.id)
    end
  end

  defp wait_until_deregistered(account_id, subagent_id, conversation_key, attempts \\ 50) do
    case Norns.Subagents.Registry.lookup(account_id, subagent_id, conversation_key) do
      :error -> :ok
      {:ok, _pid} when attempts > 0 ->
        Process.sleep(10)
        wait_until_deregistered(account_id, subagent_id, conversation_key, attempts - 1)
      {:ok, _pid} -> flunk("agent process still registered after stop")
    end
  end
end
