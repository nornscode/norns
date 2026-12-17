defmodule Norns.Subagents.ProcessToolPolicyTest do
  use Norns.DataCase, async: false

  alias Norns.Runs
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool

  setup do
    account = create_account()
    %{account: account}
  end

  defp tool(name) do
    %Tool{
      name: name,
      description: "test tool #{name}",
      input_schema: %{},
      handler: fn _ -> {:ok, "result from #{name}"} end
    }
  end

  defp allowlist_subagent(account, allowed) do
    create_subagent(account, %{
      model_config: %{"tools" => %{"mode" => "allowlist", "allowed_tools" => allowed}}
    })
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

  describe "tool advertisement" do
    test "allowlist filters offered tools; built-ins are exempt", %{account: account} do
      subagent = allowlist_subagent(account, ["allowed_tool"])

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} =
        SubagentProcess.start_link(
          subagent_id: subagent.id,
          account_id: account.id,
          tools: [tool("allowed_tool"), tool("forbidden_tool")]
        )

      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      request = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_request"))
      offered = request.payload["tools"]

      assert "allowed_tool" in offered
      refute "forbidden_tool" in offered

      for builtin <- ["wait", "ask_human", "launch_agent", "list_agents"] do
        assert builtin in offered
      end
    end

    test "the default (no policy configured) offers everything", %{account: account} do
      subagent = create_subagent(account)

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} =
        SubagentProcess.start_link(
          subagent_id: subagent.id,
          account_id: account.id,
          tools: [tool("allowed_tool"), tool("forbidden_tool")]
        )

      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      request = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_request"))

      assert "allowed_tool" in request.payload["tools"]
      assert "forbidden_tool" in request.payload["tools"]
    end
  end

  describe "Agents served by shared workers" do
    defp offered_tools(account, subagent, tools) do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, tools: tools)
      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_request")).payload["tools"]
    end

    test "a subagent with no tool list gets no worker tools", %{account: account} do
      {:ok, agent} = Norns.Agents.create_agent(account.id, %{name: "demo", workers: "shared"})
      subagent = create_subagent(account, %{agent_id: agent.id})

      offered = offered_tools(account, subagent, [tool("gmail_search"), tool("now")])

      refute "gmail_search" in offered
      refute "now" in offered
      assert "wait" in offered
    end

    test "\"mode\": \"open\" does not reopen them; named tools and packs still work", %{account: account} do
      {:ok, agent} = Norns.Agents.create_agent(account.id, %{name: "demo", workers: "shared"})

      subagent =
        create_subagent(account, %{
          agent_id: agent.id,
          model_config: %{"tools" => %{"mode" => "open", "allowed_tools" => ["now"], "packs" => ["web"]}}
        })

      offered =
        offered_tools(account, subagent, [tool("gmail_search"), tool("now"), %{tool("web_fetch") | pack: "web"}])

      assert "now" in offered
      assert "web_fetch" in offered
      refute "gmail_search" in offered
    end

    test "a call to an unlisted tool is denied", %{account: account} do
      {:ok, agent} = Norns.Agents.create_agent(account.id, %{name: "demo", workers: "shared"})
      subagent = create_subagent(account, %{agent_id: agent.id})

      LLM.set_responses([
        %{
          content: [%{"type" => "tool_use", "id" => "call_1", "name" => "gmail_search", "input" => %{}}],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} =
        SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, tools: [tool("gmail_search")])

      subscribe_and_send(pid, subagent.id, "read my mail")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      denial = Enum.find(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied"))
      assert denial.payload["tool_name"] == "gmail_search"
      assert denial.payload["reason"] == "not_allowlisted"
    end

    test "an own-workers Agent keeps today's default of every tool", %{account: account} do
      {:ok, agent} = Norns.Agents.create_agent(account.id, %{name: "mine"})
      subagent = create_subagent(account, %{agent_id: agent.id})

      offered = offered_tools(account, subagent, [tool("gmail_search")])

      assert "gmail_search" in offered
    end
  end

  describe "dispatch enforcement" do
    test "a call to a tool outside the allowlist is denied with an audit event", %{account: account} do
      subagent = allowlist_subagent(account, ["allowed_tool"])

      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "x"}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "understood"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "search for x")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      events = Runs.list_events(run.id)
      assert run.status == "completed"

      denial = Enum.find(events, &(&1.event_type == "tool_call_denied"))
      assert denial.payload["tool_name"] == "web_search"
      assert denial.payload["reason"] == "not_allowlisted"
      assert denial.payload["mode"] == "allowlist"
      assert denial.payload["requesting_agent_id"] == subagent.id

      result =
        Enum.find(events, fn e ->
          e.event_type == "tool_result" and e.payload["tool_call_id"] == "call_1"
        end)

      assert result.payload["is_error"] == true
      assert result.payload["kind"] == "tool_denied"
      assert result.payload["data"]["tool_name"] == "web_search"

      # The denial fed back to the LLM, which ran again and finished.
      assert Enum.count(events, &(&1.event_type == "llm_request")) == 2
    end

    test "built-ins still work under an empty allowlist", %{account: account} do
      subagent = allowlist_subagent(account, [])

      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => "Which channel?"}}
          ],
          stop_reason: "tool_use"
        }
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "post the report")

      payload = wait_for(:waiting_for_user)
      assert payload.question == "Which channel?"

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      refute Enum.any?(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied"))
    end

    test "an allowed tool call dispatches normally under an allowlist", %{account: account} do
      subagent = allowlist_subagent(account, ["web_search"])

      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "elixir"}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "found it"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "search for elixir")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      events = Runs.list_events(run.id)
      assert run.status == "completed"

      refute Enum.any?(events, &(&1.event_type == "tool_call_denied"))

      result =
        Enum.find(events, fn e ->
          e.event_type == "tool_result" and e.payload["tool_call_id"] == "call_1"
        end)

      assert result.payload["is_error"] == false
      assert result.payload["content"] =~ "Search results"
    end
  end

  describe "withheld built-ins" do
    defp builtins_subagent(account, builtins) do
      create_subagent(account, %{model_config: %{"tools" => %{"builtins" => builtins}}})
    end

    test "are not offered to the model", %{account: account} do
      subagent = builtins_subagent(account, ["list_agents"])

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} =
        SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, tools: [tool("worker_tool")])

      subscribe_and_send(pid, subagent.id, "hello")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      request = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_request"))
      offered = request.payload["tools"]

      assert "list_agents" in offered
      assert "worker_tool" in offered

      for withheld <- ["wait", "ask_human", "launch_agent", "inspect_run", "history_query"] do
        refute withheld in offered
      end
    end

    for name <- ["wait", "ask_human", "launch_agent", "list_agents", "inspect_run", "history_query"] do
      test "a call to a withheld #{name} is denied, not executed", %{account: account} do
        name = unquote(name)
        subagent = builtins_subagent(account, [])

        input =
          case name do
            "wait" -> %{"seconds" => 60}
            "ask_human" -> %{"question" => "Which channel?"}
            "launch_agent" -> %{"agent_name" => "anyone", "message" => "go"}
            "inspect_run" -> %{"run_id" => 1}
            _ -> %{}
          end

        LLM.set_responses([
          %{
            content: [%{"type" => "tool_use", "id" => "call_1", "name" => name, "input" => input}],
            stop_reason: "tool_use"
          },
          %{content: [%{"type" => "text", "text" => "understood"}], stop_reason: "end_turn"}
        ])

        {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
        subscribe_and_send(pid, subagent.id, "go")
        wait_for(:completed)

        run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
        events = Runs.list_events(run.id)
        assert run.status == "completed"

        denial = Enum.find(events, &(&1.event_type == "tool_call_denied"))
        assert denial.payload["tool_name"] == name
        assert denial.payload["reason"] == "builtin_withheld"

        result =
          Enum.find(events, fn e ->
            e.event_type == "tool_result" and e.payload["tool_call_id"] == "call_1"
          end)

        assert result.payload["is_error"] == true
        assert result.payload["kind"] == "tool_denied"

        # None of the built-in's own effects happened.
        for type <- ["waiting_for_timer", "waiting_for_user", "subagent_launched", "subagent_launch_denied", "subagent_list_allowed"] do
          refute Enum.any?(events, &(&1.event_type == type)), "unexpected #{type}"
        end

        assert Enum.count(events, &(&1.event_type == "llm_request")) == 2
      end
    end
  end

  describe "packs" do
    setup %{account: account} do
      packed = %{tool("provision_environment") | pack: "coding"}
      other = %{tool("post_to_slack") | pack: "slack"}

      {:ok, worker} =
        Norns.TestWorker.start_link(account: account.id, name: nil, capabilities: [:tools], worker_id: "pack-worker", tools: [packed, other])

      on_exit(fn ->
        try do
          try do GenServer.stop(worker) catch :exit, _ -> :ok end
        catch
          :exit, _ -> :ok
        end
      end)

      subagent =
        create_subagent(account, %{
          model_config: %{"tools" => %{"mode" => "allowlist", "packs" => ["coding"]}}
        })

      %{subagent: subagent}
    end

    test "a pack's tools are offered and dispatched; others are denied", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_ok", "name" => "provision_environment", "input" => %{}},
            %{"type" => "tool_use", "id" => "call_no", "name" => "post_to_slack", "input" => %{}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      subscribe_and_send(pid, subagent.id, "set up")
      wait_for(:completed)

      run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
      events = Runs.list_events(run.id)

      offered = Enum.find(events, &(&1.event_type == "llm_request")).payload["tools"]
      assert "provision_environment" in offered
      refute "post_to_slack" in offered

      result = fn id -> Enum.find(events, &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == id)) end
      assert result.("call_ok").payload["is_error"] == false
      assert result.("call_ok").payload["content"] =~ "result from provision_environment"
      assert result.("call_no").payload["kind"] == "tool_denied"

      denial = Enum.find(events, &(&1.event_type == "tool_call_denied"))
      assert denial.payload["tool_name"] == "post_to_slack"
    end
  end
end
