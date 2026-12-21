defmodule NornsWeb.CreatorKeyMintingTest do
  @moduledoc "An app gives each user a creator key of their own, and can replace one without losing its Agents."

  use NornsWeb.ConnCase, async: true

  alias Norns.{Accounts, Agents}

  setup %{conn: conn} do
    account = create_account()
    {:ok, builder} = Agents.create_agent(account.id, %{name: "Builder"})

    {:ok, app} =
      Accounts.create_api_key(account.id, %{
        name: "app",
        scope: %{"kind" => "api", "agents" => [builder.id], "acts_for_people" => true, "mints_creator_keys" => true}
      })

    {:ok, plain} = Accounts.create_api_key(account.id, %{name: "plain", scope: %{"kind" => "api", "agents" => [builder.id]}})

    %{account: account, app: as(conn, app.token), plain: as(conn, plain.token), app_key: app, admin: authenticated_conn(conn, account)}
  end

  defp as(conn, token) do
    conn |> put_req_header("authorization", "Bearer #{token}") |> put_req_header("content-type", "application/json")
  end

  test "both flags are kept on the scope", %{app_key: key} do
    assert key.scope["acts_for_people"] and key.scope["mints_creator_keys"]
    assert Accounts.ApiKey.mints_creator_keys?(key)
  end

  test "the app makes a creator key per user, and sees only its own", %{app: app, account: account, conn: conn} do
    %{"data" => %{"token" => token, "scope" => scope}} = app |> post("/api/v2/creator_keys", %{name: "user-1"}) |> json_response(201)
    assert scope == %{"kind" => "api", "agents" => "created"}

    {:ok, _other} = Accounts.create_api_key(account.id, %{name: "not-mine", scope: %{"kind" => "api", "agents" => "created"}})
    assert [%{"name" => "user-1"}] = app |> get("/api/v2/creator_keys") |> json_response(200) |> Map.fetch!("data")

    # The user's key works as a creator key.
    user = as(conn, token)
    assert %{"data" => %{"workers" => "shared"}} = user |> post("/api/v2/agents", %{name: "News"}) |> json_response(201)

    assert %{"error" => %{"name" => _}} = app |> post("/api/v2/creator_keys", %{name: "user-1"}) |> json_response(422)
  end

  test "replacing a user's key keeps their Agents; the old token stops", %{app: app, conn: conn} do
    %{"data" => %{"token" => old}} = app |> post("/api/v2/creator_keys", %{name: "user-2"}) |> json_response(201)
    %{"data" => %{"id" => agent_id}} = as(conn, old) |> post("/api/v2/agents", %{name: "Digest"}) |> json_response(201)

    %{"data" => %{"token" => new}} = app |> post("/api/v2/creator_keys/user-2/rotate") |> json_response(200)
    assert new != old

    assert as(conn, old) |> get("/api/v2/agents") |> json_response(401)
    assert [%{"id" => ^agent_id}] = as(conn, new) |> get("/api/v2/agents") |> json_response(200) |> Map.fetch!("data")
  end

  test "the app can't touch keys it didn't make", %{app: app, account: account} do
    {:ok, _} = Accounts.create_api_key(account.id, %{name: "someone", scope: %{"kind" => "api", "agents" => "created"}})
    assert app |> post("/api/v2/creator_keys/someone/rotate") |> json_response(404)
    assert app |> delete("/api/v2/creator_keys/someone") |> json_response(404)
    assert app |> delete("/api/v2/creator_keys/plain") |> json_response(404)
  end

  test "the app revokes a user's key", %{app: app, conn: conn} do
    %{"data" => %{"token" => token}} = app |> post("/api/v2/creator_keys", %{name: "user-3"}) |> json_response(201)
    assert app |> delete("/api/v2/creator_keys/user-3") |> response(204)
    assert as(conn, token) |> get("/api/v2/agents") |> json_response(401)
  end

  test "other keys can't make creator keys", %{plain: plain} do
    assert %{"error" => "forbidden"} = plain |> post("/api/v2/creator_keys", %{name: "x"}) |> json_response(403)
    assert plain |> get("/api/v2/creator_keys") |> json_response(403)
  end

  test "an admin key replaces any key in place", %{admin: admin, account: account} do
    {:ok, key} = Accounts.create_api_key(account.id, %{name: "worker-ish", scope: %{"kind" => "api", "agents" => "created"}})
    %{"data" => %{"token" => token, "name" => "worker-ish"}} = admin |> post("/api/v2/keys/worker-ish/rotate") |> json_response(200)
    assert {:ok, _, %{id: id}} = Accounts.authenticate(token)
    assert id == key.id
    refute Accounts.api_key_live?(key)
  end
end
