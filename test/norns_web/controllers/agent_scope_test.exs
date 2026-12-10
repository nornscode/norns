defmodule NornsWeb.AgentScopeTest do
  use NornsWeb.ConnCase, async: true

  alias Norns.{Agents, Runs, Accounts}

  setup %{conn: conn} do
    account = create_account()
    {:ok, agent} = Agents.create_agent(account.id, %{name: "GoodHype"})
    {:ok, key} = Accounts.create_api_key(account.id, %{name: "gh", scope: %{"kind" => "api", "agents" => [agent.id]}})

    fulla = create_subagent(account, %{name: "fulla"})
    coach = create_subagent(account, %{name: "coach", agent_id: agent.id})

    scoped =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{account: account, agent: agent, scoped: scoped, admin: authenticated_conn(conn, account), fulla: fulla, coach: coach}
  end

  defp run_for(subagent) do
    {:ok, run} = Runs.create_run(%{account_id: subagent.account_id, subagent_id: subagent.id, status: "completed", trigger_type: "message", input: %{"user_message" => "hi"}})
    run
  end

  test "a realm key sees only its realm's agents and runs", %{scoped: conn, fulla: fulla, coach: coach} do
    run_for(fulla)
    coach_run = run_for(coach)

    assert [%{"name" => "coach"}] = json_response(get(conn, "/api/v2/subagents"), 200)["data"]
    assert json_response(get(conn, "/api/v2/subagents/#{fulla.id}"), 404)
    assert json_response(get(conn, "/api/v2/subagents/#{coach.id}"), 200)

    assert [%{"id" => id}] = json_response(get(conn, "/api/v2/runs"), 200)["data"]
    assert id == coach_run.id
  end

  test "an agent created on a realm key lands in its realm", %{scoped: conn, agent: agent} do
    body = %{name: "new-bot", system_prompt: "p", status: "idle"}
    assert %{"data" => %{"agent_id" => agent_id}} = json_response(post(conn, "/api/v2/subagents", body), 201)
    assert agent_id == agent.id

    assert %{"error" => %{"agent" => ["not found"]}} =
             json_response(post(conn, "/api/v2/subagents", Map.put(body, :agent, "default")), 422)
  end

  test "an admin key creates agents in the default realm, or a named one", %{admin: conn, agent: agent, account: account} do
    body = %{name: "bot-a", system_prompt: "p", status: "idle"}
    default_id = Agents.default_agent!(account.id).id
    assert %{"data" => %{"agent_id" => ^default_id}} = json_response(post(conn, "/api/v2/subagents", body), 201)

    body = %{name: "bot-b", system_prompt: "p", status: "idle", agent: "goodhype"}
    assert %{"data" => %{"agent_id" => agent_id}} = json_response(post(conn, "/api/v2/subagents", body), 201)
    assert agent_id == agent.id
  end

  test "a realm key cannot administer the tenant", %{scoped: conn} do
    for {method, path} <- [
          {:get, "/api/v2/keys"},
          {:post, "/api/v2/agents"},
          {:get, "/api/v2/gards"},
          {:get, "/api/v2/workers"},
          {:get, "/api/v2/serverless_workers"}
        ] do
      conn = dispatch(conn, @endpoint, method, path, %{})
      assert json_response(conn, 403)["error"] == "forbidden", "#{method} #{path}"
    end
  end

  test "a realm key lists only its realms", %{scoped: conn} do
    assert [%{"slug" => "goodhype"}] = json_response(get(conn, "/api/v2/agents"), 200)["data"]
  end

  test "an admin creates a realm, mints a key for it by slug, and revokes it", %{admin: conn} do
    assert %{"data" => %{"slug" => "outreach"}} =
             json_response(post(conn, "/api/v2/agents", %{name: "Outreach"}), 201)

    assert %{"data" => %{"token" => token, "scope" => %{"kind" => "api", "agents" => [_]}}} =
             json_response(post(conn, "/api/v2/keys", %{name: "outreach", scope: %{kind: "api", agents: ["outreach"]}}), 201)

    probe = build_conn() |> put_req_header("authorization", "Bearer #{token}")
    assert json_response(get(probe, "/api/v2/subagents"), 200)["data"] == []

    assert response(delete(conn, "/api/v2/keys/outreach"), 204)
    assert json_response(get(probe, "/api/v2/subagents"), 401)
  end

  test "run webhooks made on a realm key belong to its realm", %{scoped: conn, admin: admin, agent: agent} do
    assert %{"data" => %{"agent_id" => agent_id}} =
             json_response(post(conn, "/api/v2/run_webhooks", %{url: "https://hooks.example/a"}), 201)

    assert agent_id == agent.id

    # An admin's webhook with no agent hears every agent, and an agent key does not see it.
    assert %{"data" => %{"agent_id" => nil, "id" => everywhere}} =
             json_response(post(admin, "/api/v2/run_webhooks", %{url: "https://hooks.example/b"}), 201)

    assert json_response(get(conn, "/api/v2/run_webhooks/#{everywhere}"), 404)
    assert [_] = json_response(get(conn, "/api/v2/run_webhooks"), 200)["data"]
  end

  test "triggers point only at agents of the key's realms", %{scoped: conn, fulla: fulla, coach: coach} do
    body = %{name: "daily", cron: "0 9 * * *", message: "go"}

    assert json_response(post(conn, "/api/v2/triggers", Map.put(body, :subagent_id, fulla.id)), 422)
    assert json_response(post(conn, "/api/v2/triggers", Map.put(body, :subagent_id, coach.id)), 201)
  end
end
