defmodule NornsWeb.CreatorKeyTest do
  use NornsWeb.ConnCase, async: true

  alias Norns.{Accounts, Agents, Connections}

  setup %{conn: conn} do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls"})
    {:ok, key} = Accounts.create_api_key(account.id, %{name: "builder", scope: %{"kind" => "api", "agents" => "created"}})

    creator =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{account: account, pls: pls, key: key, creator: creator, admin: authenticated_conn(conn, account)}
  end

  defp create!(conn, attrs) do
    conn |> post("/api/v2/agents", attrs) |> json_response(201) |> Map.fetch!("data")
  end

  test "the scope is stored as created" do
    account = create_account()
    {:ok, key} = Accounts.create_api_key(account.id, %{name: "b", scope: %{kind: "api", agents: "created"}})
    assert key.scope == %{"kind" => "api", "agents" => "created"}
    assert Accounts.ApiKey.creator?(key)
    assert Accounts.agents_for(key) == []
  end

  test "a creator key creates Agents on shared workers and sees only those", %{creator: conn, pls: pls, key: key} do
    agent = create!(conn, %{name: "Inbox helper"})
    assert agent["workers"] == "shared"
    assert Agents.get_agent(pls.account_id, agent["id"]).created_by_key_id == key.id

    assert [%{"id" => id}] = json_response(get(conn, "/api/v2/agents"), 200)["data"]
    assert id == agent["id"]
    assert json_response(get(conn, "/api/v2/agents/#{pls.slug}"), 404)

    assert %{"error" => %{"workers" => _}} = json_response(post(conn, "/api/v2/agents", %{name: "x", workers: "own"}), 422)
  end

  test "it changes, archives and restores its own Agents only", %{creator: conn, pls: pls} do
    agent = create!(conn, %{name: "digest"})

    assert %{"data" => %{"name" => "Weekly digest"}} =
             json_response(patch(conn, "/api/v2/agents/digest", %{name: "Weekly digest"}), 200)

    assert json_response(patch(conn, "/api/v2/agents/digest", %{workers: "own"}), 422)
    assert json_response(patch(conn, "/api/v2/agents/#{pls.slug}", %{name: "mine"}), 404)
    assert json_response(delete(conn, "/api/v2/agents/#{pls.slug}"), 404)
    assert json_response(post(conn, "/api/v2/agents/#{pls.slug}/restore"), 404)

    {:ok, _} = Agents.Definition.push(pls.account_id, Agents.get_agent(pls.account_id, agent["id"]), %{"subagents" => [%{"name" => "d", "system_prompt" => "Hi."}]})
    assert response(delete(conn, "/api/v2/agents/#{agent["id"]}"), 204)
    assert Agents.get_agent(pls.account_id, agent["id"]).archived_at

    assert %{"data" => %{"archived_at" => nil}} = json_response(post(conn, "/api/v2/agents/#{agent["id"]}/restore"), 200)
    assert Agents.get_agent(pls.account_id, pls.id).name == "pls"
  end

  test "a definition push to a new slug creates an Agent it owns", %{creator: conn, key: key, account: account} do
    body = %{subagents: [%{name: "helper", system_prompt: "Hi."}]}
    assert %{"data" => %{"agent" => %{"slug" => "reminders"}}} = json_response(put(conn, "/api/v2/agents/reminders", body), 200)
    agent = Agents.get_agent_by_slug(account.id, "reminders")
    assert agent.created_by_key_id == key.id
    assert agent.workers == "shared"

    assert [%{"name" => "helper"}] = json_response(get(conn, "/api/v2/subagents"), 200)["data"]
  end

  test "it cannot administer the account", %{creator: conn} do
    for {method, path} <- [{:get, "/api/v2/keys"}, {:post, "/api/v2/keys"}, {:get, "/api/v2/workers"}, {:get, "/api/v2/gards"}] do
      assert json_response(dispatch(conn, @endpoint, method, path, %{}), 403)
    end
  end

  test "a scoped key still cannot create or change Agents", %{account: account, pls: pls, conn: conn} do
    {:ok, key} = Accounts.create_api_key(account.id, %{name: "p", scope: %{"kind" => "api", "agents" => [pls.id]}})
    conn = conn |> put_req_header("authorization", "Bearer #{key.token}") |> put_req_header("content-type", "application/json")

    assert json_response(post(conn, "/api/v2/agents", %{name: "x"}), 403)
    assert json_response(patch(conn, "/api/v2/agents/#{pls.slug}", %{name: "y"}), 403)
    assert json_response(delete(conn, "/api/v2/agents/#{pls.slug}"), 403)
    assert json_response(put(conn, "/api/v2/agents/brand-new", %{subagents: []}), 404)
  end

  test "an admin key still manages every Agent", %{admin: conn, pls: pls} do
    assert %{"data" => %{"workers" => "own"}} = json_response(post(conn, "/api/v2/agents", %{name: "ops"}), 201)
    assert json_response(patch(conn, "/api/v2/agents/#{pls.slug}", %{name: "pls 2"}), 200)
  end

  test "it routes its Agents on open connections, never on an Agent's own", %{creator: conn, account: account, pls: pls} do
    {:ok, open} = Connections.create_connection(%{"account_id" => account.id, "name" => "platform-slack", "connector" => "slack"})
    {:ok, owned} = Connections.create_connection(%{"account_id" => account.id, "name" => "pls-slack", "connector" => "slack", "agent_id" => pls.id})

    body = %{subagents: [%{name: "helper", system_prompt: "Hi."}]}
    json_response(put(conn, "/api/v2/agents/helper-bot", body), 200)

    route =
      conn
      |> post("/api/v2/connections/#{open.id}/routes", %{agent: "helper-bot", subagent: "helper", match: %{"user" => "U1"}})
      |> json_response(201)

    assert json_response(post(conn, "/api/v2/connections/#{owned.id}/routes", %{agent: "helper-bot", subagent: "helper"}), 404)
    assert json_response(get(conn, "/api/v2/connections/#{open.id}"), 404)
    assert [] = json_response(get(conn, "/api/v2/connections"), 200)["data"]

    # Another Agent's route on the open connection is out of reach.
    {:ok, _} = Agents.Definition.push(account.id, pls, %{"subagents" => [%{"name" => "p", "system_prompt" => "Hi."}]})
    {:ok, other} = Connections.create_route(open, %{"agent_id" => pls.id, "subagent" => "p"})
    assert json_response(delete(conn, "/api/v2/connections/#{open.id}/routes/#{other.id}"), 404)

    assert response(delete(conn, "/api/v2/connections/#{open.id}/routes/#{route["data"]["id"]}"), 204)
  end

  test "it cannot join as a worker", %{key: key} do
    assert :error = NornsWeb.WorkerSocket.connect(%{"token" => key.token}, %Phoenix.Socket{}, %{})
  end

  test "over MCP it may create and update its Agents, not mint keys", %{creator: conn} do
    call = fn name, args ->
      conn
      |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/call", params: %{name: name, arguments: args}}))
      |> json_response(200)
      |> Map.fetch!("result")
    end

    assert %{"isError" => false, "structuredContent" => %{"data" => %{"slug" => "mcp-bot"}}} = call.("create_agent", %{name: "mcp-bot"})
    assert %{"isError" => false} = call.("update_agent", %{agent: "mcp-bot", name: "MCP bot"})
    assert %{"isError" => true} = call.("list_api_keys", %{})
  end

  test "a refused push to a new slug leaves no empty Agent behind", %{creator: conn, admin: admin, account: account} do
    json_response(put(admin, "/api/v2/agents/first", %{subagents: [%{name: "main", system_prompt: "Hi."}]}), 200)

    assert json_response(put(conn, "/api/v2/agents/second", %{subagents: [%{name: "main", system_prompt: "Hi."}]}), 422)
    refute Agents.get_agent_by_slug(account.id, "second")
  end
end
