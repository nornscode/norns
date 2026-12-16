defmodule NornsWeb.ConnectionControllerTest do
  use NornsWeb.ConnCase, async: true

  alias Norns.{Accounts, Agents, Connections}

  setup %{conn: conn} do
    account = create_account()
    {:ok, mimir} = Agents.create_agent(account.id, %{name: "mimir", slug: "mimir"})

    {:ok, key} =
      Accounts.create_api_key(account.id, %{
        name: "m",
        scope: %{"kind" => "api", "agents" => [mimir.id]}
      })

    {:ok, slack} =
      Connections.create_connection(%{
        "account_id" => account.id,
        "name" => "slack",
        "connector" => "slack"
      })

    scoped =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{admin: authenticated_conn(conn, account), scoped: scoped, mimir: mimir, slack: slack}
  end

  test "an update can keep a connection to one Agent, or open it again", %{
    admin: conn,
    slack: slack,
    mimir: mimir
  } do
    body =
      conn
      |> patch("/api/v2/connections/#{slack.id}", %{"agent" => "mimir"})
      |> json_response(200)

    assert body["data"]["agent_id"] == mimir.id

    body =
      conn |> patch("/api/v2/connections/#{slack.id}", %{"agent" => ""}) |> json_response(200)

    assert body["data"]["agent_id"] == nil

    body =
      conn
      |> patch("/api/v2/connections/#{slack.id}", %{"enabled" => false})
      |> json_response(200)

    assert body["data"]["agent_id"] == nil
  end

  test "a narrow key doesn't see a connection open to any Agent", %{scoped: conn, slack: slack} do
    assert conn |> get("/api/v2/connections/#{slack.id}") |> json_response(404)

    assert conn
           |> patch("/api/v2/connections/#{slack.id}", %{"agent" => "mimir"})
           |> json_response(404)
  end

  test "an Agent outside the key's scope is refused", %{
    admin: admin,
    scoped: conn,
    slack: slack,
    mimir: mimir
  } do
    {:ok, _} = Agents.create_agent(slack.account_id, %{name: "pls", slug: "pls"})
    {:ok, _} = Connections.update_connection(slack, %{"agent_id" => mimir.id})

    assert %{"error" => %{"agent" => _}} =
             conn
             |> patch("/api/v2/connections/#{slack.id}", %{"agent" => "pls"})
             |> json_response(422)

    assert admin
           |> patch("/api/v2/connections/#{slack.id}", %{"agent" => "pls"})
           |> json_response(200)
  end

  describe "routes" do
    setup %{mimir: mimir, slack: slack} do
      account = Norns.Repo.preload(mimir, :account).account
      {:ok, slack} = Connections.update_connection(slack, %{"agent_id" => mimir.id})

      {:ok, _} =
        Norns.Agents.Definition.push(account.id, mimir, %{
          "subagents" => [%{"name" => "mimir-agent", "system_prompt" => "Hi."}]
        })

      %{slack: slack}
    end

    test "a scoped key adds and removes a route for its Agent", %{scoped: conn, slack: slack} do
      body =
        conn
        |> post("/api/v2/connections/#{slack.id}/routes", %{
          "agent" => "mimir",
          "subagent" => "mimir-agent",
          "match" => %{"mention" => true}
        })
        |> json_response(201)

      route_id = body["data"]["id"]
      assert body["data"]["match"] == %{"mention" => true}

      show = conn |> get("/api/v2/connections/#{slack.id}") |> json_response(200)
      assert [%{"route_id" => ^route_id, "subagent" => "mimir-agent"}] = show["data"]["bindings"]

      assert conn |> delete("/api/v2/connections/#{slack.id}/routes/#{route_id}") |> response(204)
      assert conn |> delete("/api/v2/connections/#{slack.id}/routes/#{route_id}") |> response(404)
    end

    test "an unknown subagent or an Agent outside the key is refused", %{scoped: conn, slack: slack} do
      assert conn
             |> post("/api/v2/connections/#{slack.id}/routes", %{"agent" => "mimir", "subagent" => "x"})
             |> json_response(422)

      assert conn
             |> post("/api/v2/connections/#{slack.id}/routes", %{"agent" => "other", "subagent" => "x"})
             |> json_response(422)
    end
  end
end
