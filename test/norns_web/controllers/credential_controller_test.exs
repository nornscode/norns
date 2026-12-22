defmodule NornsWeb.CredentialControllerTest do
  use NornsWeb.ConnCase, async: true

  alias Norns.{Accounts, Agents}

  setup %{conn: conn} do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    {:ok, _other} = Agents.create_agent(account.id, %{name: "other", slug: "other"})

    {:ok, key} =
      Accounts.create_api_key(account.id, %{name: "p", scope: %{"kind" => "api", "agents" => [pls.id]}})

    scoped =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{admin: authenticated_conn(conn, account), scoped: scoped, pls: pls}
  end

  test "create, list, rotate and delete; the secret is never returned", %{admin: conn} do
    created =
      conn
      |> post("/api/v2/credentials", %{"name" => "github", "agents" => "all", "hosts" => ["api.github.com"], "secret" => "ghp_x"})
      |> json_response(201)

    assert created["data"]["kind"] == "secret"
    assert created["data"]["secret_set"] == true
    assert created["data"]["agent_id"] == nil
    assert created["data"]["agents"] == "all"
    refute inspect(created) =~ "ghp_x"

    [listed] = conn |> get("/api/v2/credentials") |> json_response(200) |> Map.fetch!("data")
    assert listed["name"] == "github"

    updated =
      conn
      |> patch("/api/v2/credentials/github", %{"secret" => "ghp_y", "hosts" => ["api.github.com", "uploads.github.com"]})
      |> json_response(200)

    assert updated["data"]["hosts"] == ["api.github.com", "uploads.github.com"]

    assert conn |> delete("/api/v2/credentials/github") |> response(204)
    assert conn |> get("/api/v2/credentials/github") |> json_response(404)
  end

  test "a narrower key's credential belongs to one of its agents", %{scoped: scoped, admin: admin, pls: pls} do
    body =
      scoped
      |> post("/api/v2/credentials", %{"name" => "gh", "hosts" => ["api.github.com"], "secret" => "x"})
      |> json_response(201)

    assert body["data"]["agent_id"] == pls.id

    assert scoped
           |> post("/api/v2/credentials", %{"name" => "gh2", "agent" => "other", "hosts" => ["api.github.com"], "secret" => "x"})
           |> json_response(422)

    {:ok, _} =
      admin
      |> post("/api/v2/credentials", %{"name" => "shared", "agents" => ["pls"], "hosts" => ["api.github.com"], "secret" => "x"})
      |> json_response(201)
      |> then(&{:ok, &1})

    names = scoped |> get("/api/v2/credentials") |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["name"])
    assert names == ["gh"]
  end

  test "a credential says which agents it is for", %{admin: admin, scoped: scoped, pls: pls} do
    attrs = %{"name" => "gh", "hosts" => ["api.github.com"], "secret" => "x"}

    assert %{"error" => %{"agent" => [message]}} = admin |> post("/api/v2/credentials", attrs) |> json_response(422)
    assert message =~ "is required"

    assert %{"error" => %{"agents" => [_]}} =
             admin |> post("/api/v2/credentials", Map.put(attrs, "agents", ["pls", "nope"])) |> json_response(422)

    assert %{"data" => %{"agents" => [id]}} =
             admin |> post("/api/v2/credentials", Map.put(attrs, "agents", ["pls"])) |> json_response(201)

    assert id == pls.id
    assert %{"data" => %{"agents" => []}} = admin |> patch("/api/v2/credentials/gh", %{"agents" => []}) |> json_response(200)
    assert %{"data" => %{"agents" => "all"}} = admin |> patch("/api/v2/credentials/gh", %{"agents" => "all"}) |> json_response(200)

    # Sharing takes a key over every agent.
    own = scoped |> post("/api/v2/credentials", Map.put(attrs, "name", "own")) |> json_response(201)
    assert own["data"]["agents"] == [pls.id]
    assert scoped |> patch("/api/v2/credentials/own", %{"agents" => "all"}) |> json_response(403)
    assert scoped |> post("/api/v2/credentials", Map.merge(attrs, %{"name" => "b", "agents" => "all"})) |> json_response(403)
  end

  test "a creator key's agent gets nothing by naming a credential it wasn't given", %{admin: admin, pls: pls} do
    account_id = pls.account_id
    {:ok, key} = Accounts.create_api_key(account_id, %{name: "u1", scope: %{"kind" => "api", "agents" => "created"}})

    admin
    |> post("/api/v2/credentials", %{"name" => "github", "agents" => ["pls"], "hosts" => ["api.github.com"], "secret" => "x"})
    |> json_response(201)

    build_conn()
    |> put_req_header("authorization", "Bearer #{key.token}")
    |> put_req_header("content-type", "application/json")
    |> put("/api/v2/agents/mine", %{subagents: [%{name: "e", system_prompt: "x", model_config: %{tools: %{credentials: ["github"]}}}]})
    |> json_response(200)

    mine = Agents.get_agent_by_slug(account_id, "mine")
    task = %{run_id: 1, task_id: "t"}
    assert Norns.Credentials.stand_ins(account_id, mine.id, ["github"], task) == %{}
    assert %{"github" => stand_in} = Norns.Credentials.stand_ins(account_id, pls.id, ["github"], task)

    # Taking it away also stops stand-ins already handed out.
    assert {:ok, "x", _, _} = Norns.Credentials.resolve(stand_in, "api.github.com")
    admin |> patch("/api/v2/credentials/github", %{"agents" => []}) |> json_response(200)
    assert {:error, :unknown_credential, _} = Norns.Credentials.resolve(stand_in, "api.github.com")
  end

  test "invalid input is a 422", %{admin: conn} do
    body = conn |> post("/api/v2/credentials", %{"name" => "Bad Name", "agents" => "all", "hosts" => [], "secret" => "x"}) |> json_response(422)
    assert body["error"]["name"]
    assert body["error"]["hosts"]
  end
end
