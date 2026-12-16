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
      |> post("/api/v2/credentials", %{"name" => "github", "hosts" => ["api.github.com"], "secret" => "ghp_x"})
      |> json_response(201)

    assert created["data"]["kind"] == "secret"
    assert created["data"]["secret_set"] == true
    assert created["data"]["agent_id"] == nil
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
      |> post("/api/v2/credentials", %{"name" => "shared", "hosts" => ["api.github.com"], "secret" => "x"})
      |> json_response(201)
      |> then(&{:ok, &1})

    names = scoped |> get("/api/v2/credentials") |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["name"])
    assert names == ["gh"]
  end

  test "invalid input is a 422", %{admin: conn} do
    body = conn |> post("/api/v2/credentials", %{"name" => "Bad Name", "hosts" => [], "secret" => "x"}) |> json_response(422)
    assert body["error"]["name"]
    assert body["error"]["hosts"]
  end
end
