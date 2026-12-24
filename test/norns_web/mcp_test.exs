defmodule NornsWeb.MCPTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.{Accounts, Agents, Runs}

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account)
    %{conn: authenticated_conn(conn, account), account: account, subagent: subagent}
  end

  defp rpc(conn, method, params \\ %{}, id \\ 1) do
    conn
    |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params}))
    |> json_response(200)
  end

  defp call_tool(conn, name, args \\ %{}) do
    %{"result" => result} = rpc(conn, "tools/call", %{name: name, arguments: args})
    result
  end

  defp run_for(subagent, attrs \\ %{}) do
    {:ok, run} =
      Runs.create_run(
        Map.merge(
          %{account_id: subagent.account_id, subagent_id: subagent.id, trigger_type: "message", input: %{"user_message" => "hi"}, status: "completed"},
          attrs
        )
      )

    run
  end

  describe "protocol" do
    test "initialize answers the client's protocol version with tools capability", %{conn: conn} do
      result = rpc(conn, "initialize", %{protocolVersion: "2025-06-18", capabilities: %{}, clientInfo: %{name: "test", version: "1"}})["result"]

      assert %{"protocolVersion" => "2025-06-18", "capabilities" => %{"tools" => _}, "serverInfo" => %{"name" => "norns"}} = result
      assert result["instructions"] =~ "list_agents"
    end

    test "an unknown protocol version gets the newest", %{conn: conn} do
      assert %{"result" => %{"protocolVersion" => "2025-11-25"}} = rpc(conn, "initialize", %{protocolVersion: "1999-01-01"})
    end

    test "a notification is accepted with no body", %{conn: conn} do
      conn = post(conn, "/mcp", Jason.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"}))
      assert response(conn, 202) == ""
    end

    test "ping, and an unknown method", %{conn: conn} do
      assert %{"result" => %{}} = rpc(conn, "ping")
      assert %{"error" => %{"code" => -32_601}} = rpc(conn, "resources/list")
    end

    test "a batch gets a reply per request", %{conn: conn} do
      body = [%{jsonrpc: "2.0", id: 1, method: "ping"}, %{jsonrpc: "2.0", method: "notifications/initialized"}, %{jsonrpc: "2.0", id: 2, method: "ping"}]
      assert [%{"id" => 1}, %{"id" => 2}] = conn |> post("/mcp", Jason.encode!(body)) |> json_response(200)
    end

    test "GET is not offered", %{conn: conn} do
      assert conn |> get("/mcp") |> response(405)
    end

    test "tools/list marks reads and destructive writes", %{conn: conn} do
      tools = rpc(conn, "tools/list")["result"]["tools"]
      by_name = Map.new(tools, &{&1["name"], &1})

      assert by_name["list_runs"]["annotations"]["readOnlyHint"] == true
      assert by_name["cancel_run"]["annotations"]["destructiveHint"] == true
      assert by_name["send_message"]["annotations"]["readOnlyHint"] == false
      assert by_name["send_message"]["annotations"]["destructiveHint"] == false
      assert Enum.all?(tools, &(&1["inputSchema"]["type"] == "object"))
    end
  end

  describe "auth" do
    test "no key is 401 with a bearer challenge" do
      conn = post(build_conn() |> put_req_header("content-type", "application/json"), "/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "ping"}))
      assert json_response(conn, 401)
      assert [~s(Bearer realm="norns")] = get_resp_header(conn, "www-authenticate")
    end

    test "a worker key is refused", %{account: account} do
      {:ok, gard} = Norns.Gards.create_gard(%{account_id: account.id, name: "box"})
      {:ok, key} = Accounts.create_api_key(account.id, %{name: "box-worker", scope: %{"kind" => "worker", "gard_id" => gard.id, "capabilities" => ["tools"]}})

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{key.token}")
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "ping"}))

      assert json_response(conn, 401)
    end

    test "a key over one Agent sees only that Agent", %{account: account, subagent: other} do
      {:ok, agent} = Agents.create_agent(account.id, %{name: "GoodHype"})
      {:ok, key} = Accounts.create_api_key(account.id, %{name: "gh", scope: %{"kind" => "api", "agents" => [agent.id]}})
      coach = create_subagent(account, %{name: "coach", agent_id: agent.id})
      run_for(other)
      coach_run = run_for(coach)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{key.token}")
        |> put_req_header("content-type", "application/json")

      assert %{"structuredContent" => %{"data" => [%{"slug" => "goodhype"}]}} = call_tool(conn, "list_agents")
      assert %{"structuredContent" => %{"data" => [%{"name" => "coach"}]}} = call_tool(conn, "list_subagents")
      assert %{"structuredContent" => %{"data" => [%{"id" => id}]}} = call_tool(conn, "list_runs")
      assert id == coach_run.id

      assert %{"isError" => true} = call_tool(conn, "get_subagent", %{subagent_id: other.id})
    end
  end

  describe "tools" do
    test "list_runs takes typed filters", %{conn: conn, subagent: subagent} do
      run_for(subagent)
      run_for(subagent, %{status: "failed"})

      assert %{"isError" => false, "structuredContent" => %{"data" => [%{"status" => "failed"}]}} =
               call_tool(conn, "list_runs", %{subagent_id: subagent.id, status: "failed", limit: 10})
    end

    test "get_run, and a run outside the account is an error result", %{conn: conn, subagent: subagent} do
      run = run_for(subagent)
      assert %{"isError" => false, "structuredContent" => %{"data" => %{"id" => id}}} = call_tool(conn, "get_run", %{run_id: run.id})
      assert id == run.id

      other = create_subagent(create_account(), %{name: "elsewhere"})
      assert %{"isError" => true} = call_tool(conn, "get_run", %{run_id: run_for(other).id})
    end

    test "get_run_events pages the log", %{conn: conn, subagent: subagent} do
      run = run_for(subagent)

      for i <- 1..5 do
        {:ok, _} = Runs.append_event(run, %{event_type: "llm_response", source: "system", payload: %{"content" => "#{i}", "step" => i}})
      end

      first = call_tool(conn, "get_run_events", %{run_id: run.id, limit: 2})["structuredContent"]
      assert length(first["data"]) == 2
      assert first["total"] == 5
      next = first["next_from_seq"]
      assert is_integer(next)

      rest = call_tool(conn, "get_run_events", %{run_id: run.id, from_seq: next, limit: 50})["structuredContent"]
      assert length(rest["data"]) == 3
      assert rest["next_from_seq"] == nil
    end

    test "record_outcome records who called", %{conn: conn, subagent: subagent} do
      run = run_for(subagent)

      assert %{"isError" => false, "structuredContent" => %{"data" => %{"label" => "good"}}} =
               call_tool(conn, "record_outcome", %{run_id: run.id, label: "good", score: 1})

      assert [%{"label" => "good"}] = call_tool(conn, "list_run_outcomes", %{run_id: run.id})["structuredContent"]["data"]
    end

    test "cancel_run on a finished run is an error result, not a protocol error", %{conn: conn, subagent: subagent} do
      run = run_for(subagent)
      assert %{"isError" => true, "structuredContent" => %{"error" => "run has already finished"}} = call_tool(conn, "cancel_run", %{run_id: run.id})
    end

    test "reply_to_run names its question; a stale one is refused", %{conn: conn, account: account, subagent: subagent} do
      Norns.TestWorker.LLM.set_responses([
        %{content: [%{"type" => "tool_use", "id" => "call_q1", "name" => "ask_human", "input" => %{"question" => "Go?"}}], stop_reason: "tool_use"},
        %{content: [%{"type" => "text", "text" => "Done."}], stop_reason: "end_turn"}
      ])

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      {:ok, run_id} = Norns.Subagents.Registry.send_message(account.id, subagent.id, "go", conversation_key: "mcp-reply")
      assert_receive {:waiting_for_user, _}, 5000

      assert %{"isError" => true, "structuredContent" => %{"error" => "stale_question", "waiting_for" => %{"tool_call_id" => "call_q1"}}} =
               call_tool(conn, "reply_to_run", %{run_id: run_id, answer: "yes", tool_call_id: "call_old"})

      assert %{"isError" => true, "structuredContent" => %{"error" => "stale_question"}} =
               call_tool(conn, "reply_to_run", %{run_id: run_id, answer: "yes", question_id: "9:call_q1"})

      assert %{"isError" => false, "structuredContent" => %{"tool_call_id" => "call_q1", "question_id" => "1:call_q1"}} =
               call_tool(conn, "reply_to_run", %{run_id: run_id, answer: "yes", question_id: "1:call_q1"})

      assert_receive {:completed, _}, 5000
    end

    test "reply_to_run without a question id is refused once the run has asked twice", %{conn: conn, account: account, subagent: subagent} do
      Norns.TestWorker.LLM.set_responses([
        %{content: [%{"type" => "tool_use", "id" => "call_q1", "name" => "ask_human", "input" => %{"question" => "One?"}}], stop_reason: "tool_use"},
        %{content: [%{"type" => "tool_use", "id" => "call_q2", "name" => "ask_human", "input" => %{"question" => "Two?"}}], stop_reason: "tool_use"}
      ])

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      {:ok, run_id} = Norns.Subagents.Registry.send_message(account.id, subagent.id, "go", conversation_key: "mcp-twice")
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q1"}}, 5000
      assert %{"isError" => false} = call_tool(conn, "reply_to_run", %{run_id: run_id, answer: "yes"})
      assert_receive {:waiting_for_user, %{tool_call_id: "call_q2"}}, 5000

      assert %{"isError" => true, "structuredContent" => %{"error" => "question_required", "waiting_for" => %{"tool_call_id" => "call_q2"}}} =
               call_tool(conn, "reply_to_run", %{run_id: run_id, answer: "yes"})
    end

    test "archive_subagent then restore_subagent", %{conn: conn, account: account} do
      spare = create_subagent(account, %{name: "spare"})
      assert %{"isError" => false} = call_tool(conn, "archive_subagent", %{subagent_id: spare.id})
      assert %{"isError" => false, "structuredContent" => %{"data" => %{"name" => "spare"}}} = call_tool(conn, "restore_subagent", %{subagent_id: spare.id})
    end

    test "update_goal changes the metric", %{conn: conn, subagent: subagent} do
      agent = Agents.get_agent(subagent.account_id, subagent.agent_id)

      %{"isError" => false, "structuredContent" => %{"data" => %{"id" => goal_id}}} =
        call_tool(conn, "create_goal", %{agent: agent.slug, subagent: subagent.name, title: "Inbox zero", target: "Empty inbox", metric: %{name: "streak", target: 15}})

      %{"tools" => tools} = rpc(conn, "tools/list")["result"]
      assert %{"inputSchema" => %{"properties" => %{"metric" => %{"type" => "object"}}}} = Enum.find(tools, &(&1["name"] == "update_goal"))

      metric = %{name: "Inbox size", unit: "conversations", target: 0, direction: "down"}
      assert %{"isError" => false} = call_tool(conn, "update_goal", %{agent: agent.slug, goal_id: goal_id, metric: metric})
      assert %{"name" => "Inbox size", "direction" => "down"} = Norns.Goals.get_goal(subagent.account_id, goal_id).metric
    end

    test "pause_agent and resume_agent", %{conn: conn, account: account} do
      agent = Agents.default_agent!(account.id)
      assert %{"isError" => false} = call_tool(conn, "pause_agent", %{agent: agent.slug})
      assert Agents.get_agent(account.id, agent.id).paused_at
      assert %{"isError" => false} = call_tool(conn, "resume_agent", %{agent: agent.slug})
      refute Agents.get_agent(account.id, agent.id).paused_at
    end

    test "a missing path argument and an unknown tool", %{conn: conn} do
      assert %{"isError" => true, "content" => [%{"text" => "missing argument: run_id"}]} = call_tool(conn, "get_run")
      assert %{"error" => %{"code" => -32_602}} = rpc(conn, "tools/call", %{name: "drop_tables"})
    end
  end

  describe "building and wiring" do
    defp ok!(result) do
      assert %{"isError" => false, "structuredContent" => content} = result
      content
    end

    test "Claude builds a Slack support bot end to end", %{conn: conn} do
      %{"data" => %{"slug" => "support"}} = ok!(call_tool(conn, "create_agent", %{name: "Support"}))

      %{"data" => %{"subagents" => [_]}} =
        ok!(
          call_tool(conn, "push_agent_definition", %{
            agent: "support",
            subagents: [%{name: "support-agent", system_prompt: "You answer support questions."}]
          })
        )

      created =
        ok!(call_tool(conn, "create_connection", %{name: "acme-slack", connector: "slack", agent: "support", secrets: %{bot_token: "xoxb-leak"}}))

      %{"data" => %{"id" => connection_id, "secrets_set" => []}} = created
      assert created["set_secrets_at"] =~ "/connections/#{connection_id}"
      refute inspect(created) =~ "xoxb"

      %{"data" => %{"id" => route_id}} =
        ok!(
          call_tool(conn, "create_route", %{
            connection_id: connection_id,
            agent: "support",
            subagent: "support-agent",
            match: %{mention: true}
          })
        )

      %{"data" => %{"bindings" => [_ | _]}} = ok!(call_tool(conn, "get_connection", %{connection_id: connection_id}))

      [%{"id" => subagent_id}] =
        ok!(call_tool(conn, "list_subagents", %{agent: "support"}))["data"]

      %{"data" => %{"id" => trigger_id}} =
        ok!(
          call_tool(conn, "create_trigger", %{
            subagent_id: subagent_id,
            name: "morning",
            cron: "30 7 * * 1-5",
            timezone: "America/Toronto",
            message: "Summarize open tickets."
          })
        )

      %{"data" => %{"enabled" => false}} = ok!(call_tool(conn, "update_trigger", %{trigger_id: trigger_id, enabled: false}))
      ok!(call_tool(conn, "delete_trigger", %{trigger_id: trigger_id}))

      %{"data" => %{"url" => url}} = ok!(call_tool(conn, "create_hook", %{subagent_id: subagent_id, name: "tickets", message_path: "text"}))
      assert url =~ ~r{^https?://.+/api/v2/hooks/}

      %{"data" => %{"token" => "nrn_" <> _, "scope" => %{"agents" => _}}} =
        ok!(call_tool(conn, "create_api_key", %{name: "support-worker", agents: ["support"]}))

      ok!(call_tool(conn, "revoke_api_key", %{name: "support-worker"}))
      ok!(call_tool(conn, "delete_route", %{connection_id: connection_id, route_id: route_id}))
      ok!(call_tool(conn, "delete_connection", %{connection_id: connection_id}))
    end

    test "an Agent created here is served by shared workers unless told otherwise", %{conn: conn} do
      %{"data" => %{"workers" => "shared"}} = ok!(call_tool(conn, "create_agent", %{name: "Demo"}))
      %{"data" => %{"workers" => "own"}} = ok!(call_tool(conn, "create_agent", %{name: "Mine", workers: "own"}))
      %{"data" => %{"workers" => "shared", "name" => "Mine 2"}} = ok!(call_tool(conn, "update_agent", %{agent: "mine", name: "Mine 2", workers: "shared"}))
    end

    test "an Agent built here is edited here: the app's boot push is skipped", %{conn: conn, account: account} do
      %{"data" => %{"definition_owner" => "norns"}} = ok!(call_tool(conn, "create_agent", %{name: "Bot"}))

      %{"data" => %{"version" => 1, "changed" => true}} =
        ok!(call_tool(conn, "push_agent_definition", %{agent: "bot", subagents: [%{name: "bot-qa", system_prompt: "Edited in Norns."}]}))

      # An app pushing at boot (the REST API, source "code" by default).
      %{"data" => data} =
        conn
        |> put("/api/v2/agents/bot", %{"subagents" => [%{"name" => "bot-qa", "system_prompt" => "From code."}]})
        |> json_response(200)

      assert %{"changed" => false, "version" => 1, "skipped" => "definition is edited in Norns"} = data
      assert %{system_prompt: "Edited in Norns."} = Norns.Subagents.get_subagent_by_name(account.id, "bot-qa")

      # Handing it back to code lets the push through.
      %{"data" => %{"definition_owner" => "code"}} = ok!(call_tool(conn, "update_agent", %{agent: "bot", definition_owner: "code"}))

      assert %{"data" => %{"changed" => true, "version" => 2}} =
               conn
               |> put("/api/v2/agents/bot", %{"subagents" => [%{"name" => "bot-qa", "system_prompt" => "From code."}]})
               |> json_response(200)
    end

    test "grants between two Agents", %{conn: conn} do
      ok!(call_tool(conn, "create_agent", %{name: "Family"}))
      assert %{"data" => %{"incoming" => [], "outgoing" => []}} = ok!(call_tool(conn, "list_grants", %{agent: "family"}))
    end

    test "account-wide tools refuse a key over some Agents", %{account: account} do
      {:ok, agent} = Agents.create_agent(account.id, %{name: "GoodHype"})

      {:ok, key} =
        Accounts.create_api_key(account.id, %{name: "gh", scope: %{"kind" => "api", "agents" => [agent.id]}})

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{key.token}")
        |> put_req_header("content-type", "application/json")

      for {tool, args} <- [{"create_agent", %{name: "Sneaky"}}, {"create_api_key", %{name: "wider", agents: ["default"]}}, {"list_workers", %{}}] do
        assert %{"isError" => true, "content" => [%{"text" => text}]} = call_tool(conn, tool, args)
        assert text =~ "every Agent"
      end

      refute Agents.resolve(account.id, "sneaky")
    end

    test "list_credentials points at the dashboard for new ones", %{conn: conn} do
      assert %{"data" => [], "add_credentials_at" => url} = ok!(call_tool(conn, "list_credentials"))
      assert url =~ "/credentials"
    end
  end
end
