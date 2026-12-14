defmodule NornsWeb.SubagentControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    account = create_account()
    conn = authenticated_conn(conn, account)
    %{conn: conn, account: account}
  end

  describe "POST /api/v2/subagents" do
    test "creates an agent", %{conn: conn} do
      params = %{
        "name" => "test-agent",
        "system_prompt" => "You are helpful.",
        "status" => "idle"
      }

      conn = post(conn, "/api/v2/subagents", params)
      assert %{"data" => %{"id" => _, "name" => "test-agent"}} = json_response(conn, 201)
    end

    test "returns 422 for invalid params", %{conn: conn} do
      conn = post(conn, "/api/v2/subagents", %{"name" => ""})
      assert %{"error" => _} = json_response(conn, 422)
    end

    test "takes an input policy in model_config and refuses a typo", %{conn: conn} do
      params = %{"name" => "steered", "system_prompt" => "You are helpful."}

      assert %{"data" => %{"id" => _}} =
               conn
               |> post("/api/v2/subagents", Map.put(params, "model_config", %{"input_policy" => "steer", "debounce_ms" => 1000}))
               |> json_response(201)

      assert %{"error" => _} =
               conn
               |> post("/api/v2/subagents", %{params | "name" => "typo"} |> Map.put("model_config", %{"input_policy" => "steering"}))
               |> json_response(422)

      assert %{"error" => _} =
               conn
               |> post("/api/v2/subagents", %{params | "name" => "slow"} |> Map.put("model_config", %{"debounce_ms" => 60_000}))
               |> json_response(422)
    end
  end

  describe "agent roles" do
    test "carries the derived role, and a pinned one", %{conn: conn, account: account} do
      lead = create_subagent(account, %{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout"]}}})
      scout = create_subagent(account, %{name: "scout"})

      roles =
        conn
        |> get("/api/v2/subagents")
        |> json_response(200)
        |> Map.fetch!("data")
        |> Map.new(&{&1["name"], {&1["role"], &1["role_pinned"]}})

      assert roles == %{"lead" => {"entry_point", false}, "scout" => {"subagent", false}}

      assert %{"data" => %{"role" => "subagent"}} = conn |> get("/api/v2/subagents/#{scout.id}") |> json_response(200)

      assert %{"data" => %{"role" => "subagent", "role_pinned" => true}} =
               conn |> put("/api/v2/subagents/#{lead.id}", %{"role" => "subagent"}) |> json_response(200)

      assert %{"error" => %{"role" => _}} = conn |> put("/api/v2/subagents/#{lead.id}", %{"role" => "boss"}) |> json_response(422)
    end
  end

  describe "GET /api/v2/subagents" do
    test "lists agents for tenant", %{conn: conn, account: account} do
      create_subagent(account)
      create_subagent(account)

      conn = get(conn, "/api/v2/subagents")
      assert %{"data" => subagents} = json_response(conn, 200)
      assert length(subagents) == 2
    end
  end

  describe "GET /api/v2/subagents/:id" do
    test "shows an agent", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      conn = get(conn, "/api/v2/subagents/#{subagent.id}")
      assert %{"data" => %{"id" => id}} = json_response(conn, 200)
      assert id == subagent.id
    end

    test "returns 404 for non-existent agent", %{conn: conn} do
      conn = get(conn, "/api/v2/subagents/999999")
      assert json_response(conn, 404)
    end
  end

  describe "DELETE /api/v2/subagents/:id" do
    test "archives an agent, leaving its runs and freeing its name", %{conn: conn, account: account} do
      subagent = create_subagent(account, %{name: "smoke-test"})
      {:ok, run} = Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "completed"})

      assert response(delete(conn, "/api/v2/subagents/#{subagent.id}"), 204)

      # Gone from the list, but the log it produced is untouched.
      assert %{"data" => []} = json_response(get(conn, "/api/v2/subagents"), 200)
      assert %{"data" => %{"id" => id}} = json_response(get(conn, "/api/v2/runs/#{run.id}"), 200)
      assert id == run.id

      # And the name is free again — the point of archiving a stale subagent.
      assert %{"data" => %{"name" => "smoke-test"}} =
               json_response(post(conn, "/api/v2/subagents", %{"name" => "smoke-test", "system_prompt" => "again", "status" => "idle"}), 201)
    end

    test "refuses while a run is in flight, unless forced", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      {:ok, _} = Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "running"})

      assert %{"error" => error} = json_response(delete(conn, "/api/v2/subagents/#{subagent.id}"), 409)
      assert error =~ "active run"

      assert response(delete(conn, "/api/v2/subagents/#{subagent.id}?force=true"), 204)
    end

    test "is idempotent enough to 404 the second time", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      assert response(delete(conn, "/api/v2/subagents/#{subagent.id}"), 204)
      assert json_response(delete(conn, "/api/v2/subagents/#{subagent.id}"), 404)
    end

    test "will not archive another tenant's agent", %{conn: conn} do
      other = create_account()
      subagent = create_subagent(other)
      assert json_response(delete(conn, "/api/v2/subagents/#{subagent.id}"), 404)
      refute Norns.Subagents.get_subagent!(subagent.id).archived_at
    end
  end


  describe "GET /api/v2/subagents/:id/status" do
    test "returns running status", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      Norns.Subagents.Registry.start_subagent(subagent.id, account.id)

      conn = get(conn, "/api/v2/subagents/#{subagent.id}/status")
      assert %{"data" => %{"status" => "idle"}} = json_response(conn, 200)

      Norns.Subagents.Registry.stop_subagent(account.id, subagent.id)
    end

    test "returns stopped status when not running", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      conn = get(conn, "/api/v2/subagents/#{subagent.id}/status")
      assert %{"data" => %{"status" => "stopped"}} = json_response(conn, 200)
    end
  end

  describe "POST /api/v2/subagents/:id/messages" do
    test "accepts a message and starts the agent if needed", %{conn: conn, account: account} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      subagent = create_subagent(account)
      conn = post(conn, "/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hello"})
      assert %{"status" => "accepted"} = json_response(conn, 202)

      Process.sleep(100)
      Norns.Subagents.Registry.stop_subagent(account.id, subagent.id)
    end

    test "passes an optional conversation_key through", %{conn: conn, account: account} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      subagent =
        create_subagent(account, %{
          model_config: %{"mode" => "conversation"}
        })

      conn =
        post(conn, "/api/v2/subagents/#{subagent.id}/messages", %{
          "content" => "hello",
          "conversation_key" => "slack:C123"
        })

      assert %{"status" => "accepted"} = json_response(conn, 202)
      Process.sleep(100)

      conversation = Norns.Conversations.get_conversation_by_subagent_key!(subagent.id, "slack:C123")
      assert conversation.message_count == 2

      Norns.Subagents.Registry.stop_subagent(account.id, subagent.id, "slack:C123")
    end

    test "records who started the run: key, source and the run that asked", %{conn: conn, account: account} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      manager = create_subagent(account)
      helper = create_subagent(account)
      {:ok, asking} = Norns.Runs.create_run(%{account_id: account.id, subagent_id: manager.id, trigger_type: "message"})

      %{"run_id" => first} =
        conn |> post("/api/v2/subagents/#{manager.id}/messages", %{"content" => "hi", "source" => "signal"}) |> json_response(202)

      %{"run_id" => second} =
        conn
        |> post("/api/v2/subagents/#{helper.id}/messages", %{"content" => "remind", "origin_run_id" => asking.id})
        |> json_response(202)

      assert %{origin: %{"kind" => "api", "api_key" => "test", "source" => "signal"}, origin_run_id: nil} =
               Norns.Runs.get_run!(first)

      assert %{origin: %{"kind" => "run", "run_id" => run_id}, origin_run_id: run_id} = Norns.Runs.get_run!(second)
      assert run_id == asking.id

      assert %{"data" => %{"origin" => %{"kind" => "run"}, "origin_run_id" => ^run_id}} =
               conn |> get("/api/v2/runs/#{second}") |> json_response(200)

      assert [asking.id, second] == Norns.Runs.list_origin_tree(account.id, asking.id) |> Enum.map(& &1.id)

      Process.sleep(100)
      Norns.Subagents.Registry.stop_subagent(account.id, manager.id)
    end

    test "refuses an origin run from another realm", %{conn: conn, account: account} do
      {:ok, other} = Norns.Agents.create_agent(account.id, %{"name" => "Other"})
      stranger = create_subagent(account, %{agent_id: other.id})
      {:ok, run} = Norns.Runs.create_run(%{account_id: account.id, subagent_id: stranger.id, trigger_type: "message"})
      subagent = create_subagent(account)

      assert %{"error" => %{"origin_run_id" => _}} =
               conn
               |> post("/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hi", "origin_run_id" => run.id})
               |> json_response(422)
    end

    test "refuses an unknown input_policy", %{conn: conn, account: account} do
      subagent = create_subagent(account)

      assert %{"error" => %{"input_policy" => [_]}} =
               conn
               |> post("/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hi", "input_policy" => "shout"})
               |> json_response(422)
    end

    test "returns 404 for unknown agent", %{conn: conn} do
      conn = post(conn, "/api/v2/subagents/999999/messages", %{"content" => "hello"})
      assert %{"error" => "not found"} = json_response(conn, 404)
    end
  end

  describe "conversation endpoints" do
    test "lists, shows, and deletes conversations for an agent", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      {:ok, conversation} =
        Norns.Conversations.create_conversation(%{
          subagent_id: subagent.id,
          account_id: account.id,
          key: "slack:C123",
          messages: [%{role: "user", content: "hi"}]
        })

      conn = get(conn, "/api/v2/subagents/#{subagent.id}/conversations")
      assert %{"data" => [%{"key" => "slack:C123"}]} = json_response(conn, 200)

      conn = get(conn, "/api/v2/subagents/#{subagent.id}/conversations/#{conversation.key}")
      assert %{"data" => %{"key" => "slack:C123"}} = json_response(conn, 200)

      conn = delete(conn, "/api/v2/subagents/#{subagent.id}/conversations/#{conversation.key}")
      assert %{"status" => "deleted"} = json_response(conn, 200)
    end
  end

  describe "GET /api/v2/subagents/:id/runs" do
    test "lists runs for agent", %{conn: conn, account: account} do
      subagent = create_subagent(account)

      Norns.Runs.create_run(%{
        subagent_id: subagent.id,
        account_id: account.id,
        trigger_type: "message",
        input: %{},
        status: "completed"
      })

      conn = get(conn, "/api/v2/subagents/#{subagent.id}/runs")
      assert %{"data" => [_run]} = json_response(conn, 200)
    end
  end

  describe "authentication" do
    test "returns 401 without token" do
      conn = build_conn() |> get("/api/v2/subagents")
      assert json_response(conn, 401)
    end

    test "returns 401 with invalid token" do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer invalid-token")
        |> get("/api/v2/subagents")

      assert json_response(conn, 401)
    end
  end
end
