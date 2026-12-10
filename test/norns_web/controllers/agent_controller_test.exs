defmodule NornsWeb.AgentControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    tenant = create_tenant()
    conn = authenticated_conn(conn, tenant)
    %{conn: conn, tenant: tenant}
  end

  describe "POST /api/v1/agents" do
    test "creates an agent", %{conn: conn} do
      params = %{
        "name" => "test-agent",
        "system_prompt" => "You are helpful.",
        "status" => "idle"
      }

      conn = post(conn, "/api/v1/agents", params)
      assert %{"data" => %{"id" => _, "name" => "test-agent"}} = json_response(conn, 201)
    end

    test "returns 422 for invalid params", %{conn: conn} do
      conn = post(conn, "/api/v1/agents", %{"name" => ""})
      assert %{"error" => _} = json_response(conn, 422)
    end
  end

  describe "agent roles" do
    test "carries the derived role, and a pinned one", %{conn: conn, tenant: tenant} do
      lead = create_agent(tenant, %{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout"]}}})
      scout = create_agent(tenant, %{name: "scout"})

      roles =
        conn
        |> get("/api/v1/agents")
        |> json_response(200)
        |> Map.fetch!("data")
        |> Map.new(&{&1["name"], {&1["role"], &1["role_pinned"]}})

      assert roles == %{"lead" => {"entry_point", false}, "scout" => {"subagent", false}}

      assert %{"data" => %{"role" => "subagent"}} = conn |> get("/api/v1/agents/#{scout.id}") |> json_response(200)

      assert %{"data" => %{"role" => "subagent", "role_pinned" => true}} =
               conn |> put("/api/v1/agents/#{lead.id}", %{"role" => "subagent"}) |> json_response(200)

      assert %{"error" => %{"role" => _}} = conn |> put("/api/v1/agents/#{lead.id}", %{"role" => "boss"}) |> json_response(422)
    end
  end

  describe "GET /api/v1/agents" do
    test "lists agents for tenant", %{conn: conn, tenant: tenant} do
      create_agent(tenant)
      create_agent(tenant)

      conn = get(conn, "/api/v1/agents")
      assert %{"data" => agents} = json_response(conn, 200)
      assert length(agents) == 2
    end
  end

  describe "GET /api/v1/agents/:id" do
    test "shows an agent", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant)
      conn = get(conn, "/api/v1/agents/#{agent.id}")
      assert %{"data" => %{"id" => id}} = json_response(conn, 200)
      assert id == agent.id
    end

    test "returns 404 for non-existent agent", %{conn: conn} do
      conn = get(conn, "/api/v1/agents/999999")
      assert json_response(conn, 404)
    end
  end

  describe "DELETE /api/v1/agents/:id" do
    test "archives an agent, leaving its runs and freeing its name", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant, %{name: "smoke-test"})
      {:ok, run} = Norns.Runs.create_run(%{agent_id: agent.id, tenant_id: tenant.id, trigger_type: "message", input: %{}, status: "completed"})

      assert response(delete(conn, "/api/v1/agents/#{agent.id}"), 204)

      # Gone from the list, but the log it produced is untouched.
      assert %{"data" => []} = json_response(get(conn, "/api/v1/agents"), 200)
      assert %{"data" => %{"id" => id}} = json_response(get(conn, "/api/v1/runs/#{run.id}"), 200)
      assert id == run.id

      # And the name is free again — the point of archiving a stale agent.
      assert %{"data" => %{"name" => "smoke-test"}} =
               json_response(post(conn, "/api/v1/agents", %{"name" => "smoke-test", "system_prompt" => "again", "status" => "idle"}), 201)
    end

    test "refuses while a run is in flight, unless forced", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant)
      {:ok, _} = Norns.Runs.create_run(%{agent_id: agent.id, tenant_id: tenant.id, trigger_type: "message", input: %{}, status: "running"})

      assert %{"error" => error} = json_response(delete(conn, "/api/v1/agents/#{agent.id}"), 409)
      assert error =~ "active run"

      assert response(delete(conn, "/api/v1/agents/#{agent.id}?force=true"), 204)
    end

    test "is idempotent enough to 404 the second time", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant)
      assert response(delete(conn, "/api/v1/agents/#{agent.id}"), 204)
      assert json_response(delete(conn, "/api/v1/agents/#{agent.id}"), 404)
    end

    test "will not archive another tenant's agent", %{conn: conn} do
      other = create_tenant()
      agent = create_agent(other)
      assert json_response(delete(conn, "/api/v1/agents/#{agent.id}"), 404)
      refute Norns.Agents.get_agent!(agent.id).archived_at
    end
  end


  describe "GET /api/v1/agents/:id/status" do
    test "returns running status", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant)
      Norns.Agents.Registry.start_agent(agent.id, tenant.id)

      conn = get(conn, "/api/v1/agents/#{agent.id}/status")
      assert %{"data" => %{"status" => "idle"}} = json_response(conn, 200)

      Norns.Agents.Registry.stop_agent(tenant.id, agent.id)
    end

    test "returns stopped status when not running", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant)
      conn = get(conn, "/api/v1/agents/#{agent.id}/status")
      assert %{"data" => %{"status" => "stopped"}} = json_response(conn, 200)
    end
  end

  describe "POST /api/v1/agents/:id/messages" do
    test "accepts a message and starts the agent if needed", %{conn: conn, tenant: tenant} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      agent = create_agent(tenant)
      conn = post(conn, "/api/v1/agents/#{agent.id}/messages", %{"content" => "hello"})
      assert %{"status" => "accepted"} = json_response(conn, 202)

      Process.sleep(100)
      Norns.Agents.Registry.stop_agent(tenant.id, agent.id)
    end

    test "passes an optional conversation_key through", %{conn: conn, tenant: tenant} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      agent =
        create_agent(tenant, %{
          model_config: %{"mode" => "conversation"}
        })

      conn =
        post(conn, "/api/v1/agents/#{agent.id}/messages", %{
          "content" => "hello",
          "conversation_key" => "slack:C123"
        })

      assert %{"status" => "accepted"} = json_response(conn, 202)
      Process.sleep(100)

      conversation = Norns.Conversations.get_conversation_by_agent_key!(agent.id, "slack:C123")
      assert conversation.message_count == 2

      Norns.Agents.Registry.stop_agent(tenant.id, agent.id, "slack:C123")
    end

    test "records who started the run: key, source and the run that asked", %{conn: conn, tenant: tenant} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      manager = create_agent(tenant)
      helper = create_agent(tenant)
      {:ok, asking} = Norns.Runs.create_run(%{tenant_id: tenant.id, agent_id: manager.id, trigger_type: "message"})

      %{"run_id" => first} =
        conn |> post("/api/v1/agents/#{manager.id}/messages", %{"content" => "hi", "source" => "signal"}) |> json_response(202)

      %{"run_id" => second} =
        conn
        |> post("/api/v1/agents/#{helper.id}/messages", %{"content" => "remind", "origin_run_id" => asking.id})
        |> json_response(202)

      assert %{origin: %{"kind" => "api", "api_key" => "legacy", "source" => "signal"}, origin_run_id: nil} =
               Norns.Runs.get_run!(first)

      assert %{origin: %{"kind" => "run", "run_id" => run_id}, origin_run_id: run_id} = Norns.Runs.get_run!(second)
      assert run_id == asking.id

      assert %{"data" => %{"origin" => %{"kind" => "run"}, "origin_run_id" => ^run_id}} =
               conn |> get("/api/v1/runs/#{second}") |> json_response(200)

      assert [asking.id, second] == Norns.Runs.list_origin_tree(tenant.id, asking.id) |> Enum.map(& &1.id)

      Process.sleep(100)
      Norns.Agents.Registry.stop_agent(tenant.id, manager.id)
    end

    test "refuses an origin run from another realm", %{conn: conn, tenant: tenant} do
      {:ok, other} = Norns.Realms.create_realm(tenant.id, %{"name" => "Other"})
      stranger = create_agent(tenant, %{realm_id: other.id})
      {:ok, run} = Norns.Runs.create_run(%{tenant_id: tenant.id, agent_id: stranger.id, trigger_type: "message"})
      agent = create_agent(tenant)

      assert %{"error" => %{"origin_run_id" => _}} =
               conn
               |> post("/api/v1/agents/#{agent.id}/messages", %{"content" => "hi", "origin_run_id" => run.id})
               |> json_response(422)
    end

    test "returns 404 for unknown agent", %{conn: conn} do
      conn = post(conn, "/api/v1/agents/999999/messages", %{"content" => "hello"})
      assert %{"error" => "not found"} = json_response(conn, 404)
    end
  end

  describe "conversation endpoints" do
    test "lists, shows, and deletes conversations for an agent", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant)
      {:ok, conversation} =
        Norns.Conversations.create_conversation(%{
          agent_id: agent.id,
          tenant_id: tenant.id,
          key: "slack:C123",
          messages: [%{role: "user", content: "hi"}]
        })

      conn = get(conn, "/api/v1/agents/#{agent.id}/conversations")
      assert %{"data" => [%{"key" => "slack:C123"}]} = json_response(conn, 200)

      conn = get(conn, "/api/v1/agents/#{agent.id}/conversations/#{conversation.key}")
      assert %{"data" => %{"key" => "slack:C123"}} = json_response(conn, 200)

      conn = delete(conn, "/api/v1/agents/#{agent.id}/conversations/#{conversation.key}")
      assert %{"status" => "deleted"} = json_response(conn, 200)
    end
  end

  describe "GET /api/v1/agents/:id/runs" do
    test "lists runs for agent", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant)

      Norns.Runs.create_run(%{
        agent_id: agent.id,
        tenant_id: tenant.id,
        trigger_type: "message",
        input: %{},
        status: "completed"
      })

      conn = get(conn, "/api/v1/agents/#{agent.id}/runs")
      assert %{"data" => [_run]} = json_response(conn, 200)
    end
  end

  describe "authentication" do
    test "returns 401 without token" do
      conn = build_conn() |> get("/api/v1/agents")
      assert json_response(conn, 401)
    end

    test "returns 401 with invalid token" do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer invalid-token")
        |> get("/api/v1/agents")

      assert json_response(conn, 401)
    end
  end
end
