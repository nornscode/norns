defmodule NornsWeb.RealmScopeTest do
  use NornsWeb.ConnCase, async: true

  alias Norns.{Realms, Runs, Tenants}

  setup %{conn: conn} do
    tenant = create_tenant()
    {:ok, realm} = Realms.create_realm(tenant.id, %{name: "GoodHype"})
    {:ok, key} = Tenants.create_api_key(tenant.id, %{name: "gh", scope: %{"kind" => "api", "realms" => [realm.id]}})

    fulla = create_agent(tenant, %{name: "fulla"})
    coach = create_agent(tenant, %{name: "coach", realm_id: realm.id})

    scoped =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{tenant: tenant, realm: realm, scoped: scoped, admin: authenticated_conn(conn, tenant), fulla: fulla, coach: coach}
  end

  defp run_for(agent) do
    {:ok, run} = Runs.create_run(%{tenant_id: agent.tenant_id, agent_id: agent.id, status: "completed", trigger_type: "message", input: %{"user_message" => "hi"}})
    run
  end

  test "a realm key sees only its realm's agents and runs", %{scoped: conn, fulla: fulla, coach: coach} do
    run_for(fulla)
    coach_run = run_for(coach)

    assert [%{"name" => "coach"}] = json_response(get(conn, "/api/v1/agents"), 200)["data"]
    assert json_response(get(conn, "/api/v1/agents/#{fulla.id}"), 404)
    assert json_response(get(conn, "/api/v1/agents/#{coach.id}"), 200)

    assert [%{"id" => id}] = json_response(get(conn, "/api/v1/runs"), 200)["data"]
    assert id == coach_run.id
  end

  test "an agent created on a realm key lands in its realm", %{scoped: conn, realm: realm} do
    body = %{name: "new-bot", system_prompt: "p", status: "idle"}
    assert %{"data" => %{"realm_id" => realm_id}} = json_response(post(conn, "/api/v1/agents", body), 201)
    assert realm_id == realm.id

    assert %{"error" => %{"realm" => ["not found"]}} =
             json_response(post(conn, "/api/v1/agents", Map.put(body, :realm, "default")), 422)
  end

  test "an admin key creates agents in the default realm, or a named one", %{admin: conn, realm: realm, tenant: tenant} do
    body = %{name: "bot-a", system_prompt: "p", status: "idle"}
    default_id = Realms.default_realm!(tenant.id).id
    assert %{"data" => %{"realm_id" => ^default_id}} = json_response(post(conn, "/api/v1/agents", body), 201)

    body = %{name: "bot-b", system_prompt: "p", status: "idle", realm: "goodhype"}
    assert %{"data" => %{"realm_id" => realm_id}} = json_response(post(conn, "/api/v1/agents", body), 201)
    assert realm_id == realm.id
  end

  test "a realm key cannot administer the tenant", %{scoped: conn} do
    for {method, path} <- [
          {:get, "/api/v1/api_keys"},
          {:post, "/api/v1/realms"},
          {:get, "/api/v1/gards"},
          {:get, "/api/v1/workers"},
          {:get, "/api/v1/serverless_workers"}
        ] do
      conn = dispatch(conn, @endpoint, method, path, %{})
      assert json_response(conn, 403)["error"] == "forbidden", "#{method} #{path}"
    end
  end

  test "a realm key lists only its realms", %{scoped: conn} do
    assert [%{"slug" => "goodhype"}] = json_response(get(conn, "/api/v1/realms"), 200)["data"]
  end

  test "an admin creates a realm, mints a key for it by slug, and revokes it", %{admin: conn} do
    assert %{"data" => %{"slug" => "outreach"}} =
             json_response(post(conn, "/api/v1/realms", %{name: "Outreach"}), 201)

    assert %{"data" => %{"token" => token, "scope" => %{"kind" => "api", "realms" => [_]}}} =
             json_response(post(conn, "/api/v1/api_keys", %{name: "outreach", scope: %{kind: "api", realms: ["outreach"]}}), 201)

    probe = build_conn() |> put_req_header("authorization", "Bearer #{token}")
    assert json_response(get(probe, "/api/v1/agents"), 200)["data"] == []

    assert response(delete(conn, "/api/v1/api_keys/outreach"), 204)
    assert json_response(get(probe, "/api/v1/agents"), 401)
  end

  test "run webhooks made on a realm key belong to its realm", %{scoped: conn, admin: admin, realm: realm} do
    assert %{"data" => %{"realm_id" => realm_id}} =
             json_response(post(conn, "/api/v1/run_webhooks", %{url: "https://hooks.example/a"}), 201)

    assert realm_id == realm.id

    # An admin's webhook with no realm hears every realm, and a realm key does not see it.
    assert %{"data" => %{"realm_id" => nil, "id" => everywhere}} =
             json_response(post(admin, "/api/v1/run_webhooks", %{url: "https://hooks.example/b"}), 201)

    assert json_response(get(conn, "/api/v1/run_webhooks/#{everywhere}"), 404)
    assert [_] = json_response(get(conn, "/api/v1/run_webhooks"), 200)["data"]
  end

  test "triggers point only at agents of the key's realms", %{scoped: conn, fulla: fulla, coach: coach} do
    body = %{name: "daily", cron: "0 9 * * *", message: "go"}

    assert json_response(post(conn, "/api/v1/triggers", Map.put(body, :agent_id, fulla.id)), 422)
    assert json_response(post(conn, "/api/v1/triggers", Map.put(body, :agent_id, coach.id)), 201)
  end
end
