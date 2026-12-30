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

  describe "norns-creator-key: the app works as one of its keys" do
    setup %{app: app, conn: conn} do
      [one, two] =
        for name <- ["user-1", "user-2"] do
          %{"data" => %{"token" => token}} = app |> post("/api/v2/creator_keys", %{name: name}) |> json_response(201)
          %{"data" => agent} = as(conn, token) |> post("/api/v2/agents", %{name: "Agent of #{name}"}) |> json_response(201)
          agent
        end

      %{one: one, two: two, as_one: put_req_header(app, "norns-creator-key", "user-1")}
    end

    test "it reaches that key's Agents and no others", %{app: app, as_one: as_one, one: one, two: two} do
      conn = get(as_one, "/api/v2/agents")
      assert Enum.map(json_response(conn, 200)["data"], & &1["id"]) == [one["id"]]
      assert get_resp_header(conn, "norns-creator-key") == ["user-1"]

      assert as_one |> get("/api/v2/agents/#{two["slug"]}") |> json_response(404)
      assert as_one |> post("/api/v2/agents/#{two["slug"]}/pause") |> json_response(404)
      assert as_one |> get("/api/v2/agents/builder") |> json_response(404)

      # Without the header the app sees only its own Agents.
      conn = get(app, "/api/v2/agents")
      assert Enum.map(json_response(conn, 200)["data"], & &1["slug"]) == ["builder"]
      assert get_resp_header(conn, "norns-creator-key") == []
    end

    test "an Agent made this way belongs to that key", %{as_one: as_one, app: app} do
      %{"data" => %{"slug" => slug}} = as_one |> post("/api/v2/agents", %{name: "By hand"}) |> json_response(201)
      assert as_one |> get("/api/v2/agents/#{slug}") |> json_response(200)
      assert app |> put_req_header("norns-creator-key", "user-2") |> get("/api/v2/agents/#{slug}") |> json_response(404)
    end

    test "it can't make or list keys that way", %{as_one: as_one} do
      assert as_one |> get("/api/v2/creator_keys") |> json_response(403)
    end

    test "only the key that made it, and only by its name", %{app: app, plain: plain, admin: admin, account: account} do
      {:ok, _} = Accounts.create_api_key(account.id, %{name: "not-mine", scope: %{"kind" => "api", "agents" => "created"}})
      assert app |> put_req_header("norns-creator-key", "not-mine") |> get("/api/v2/agents") |> json_response(403)
      assert app |> put_req_header("norns-creator-key", "nobody") |> get("/api/v2/agents") |> json_response(403)
      assert plain |> put_req_header("norns-creator-key", "user-1") |> get("/api/v2/agents") |> json_response(403)
      assert admin |> put_req_header("norns-creator-key", "user-1") |> get("/api/v2/agents") |> json_response(403)
    end
  end

  describe "limits on an app's keys" do
    setup %{conn: conn, account: account} do
      {:ok, builder} = Agents.create_agent(account.id, %{name: "Builder 2"})

      {:ok, app} =
        Accounts.create_api_key(account.id, %{
          name: "capped-app",
          scope: %{"kind" => "api", "agents" => [builder.id], "mints_creator_keys" => true, "max_minted_keys" => 2, "minted_daily_cap_usd" => 5}
        })

      %{capped: as(conn, app.token)}
    end

    test "the scope keeps the limits" , %{account: account} do
      {:ok, key} = Accounts.create_api_key(account.id, %{name: "l", scope: %{"kind" => "api", "mints_creator_keys" => true, "max_minted_keys" => 3}})
      assert key.scope["max_minted_keys"] == 3
      assert {:error, _} = Accounts.create_api_key(account.id, %{name: "m", scope: %{"kind" => "api", "mints_creator_keys" => true, "max_minted_keys" => 0}})
    end

    test "it makes no more keys than max_minted_keys", %{capped: app} do
      assert app |> post("/api/v2/creator_keys", %{name: "a"}) |> json_response(201)
      assert app |> post("/api/v2/creator_keys", %{name: "b"}) |> json_response(201)
      assert %{"error" => %{"name" => _}} = app |> post("/api/v2/creator_keys", %{name: "c"}) |> json_response(422)
    end

    test "every key gets the daily cap, and can't go past it", %{capped: app} do
      %{"data" => %{"spend_caps" => %{"daily_usd" => "5"}}} = app |> post("/api/v2/creator_keys", %{name: "a"}) |> json_response(201)

      assert %{"error" => %{"spend_caps" => _}} =
               app |> post("/api/v2/creator_keys", %{name: "b", spend_caps: %{daily_usd: 50}}) |> json_response(422)

      assert %{"data" => %{"spend_caps" => %{"daily_usd" => "2", "hourly_usd" => "0.5"}, "spend" => %{"daily" => _}}} =
               app |> patch("/api/v2/creator_keys/a", %{spend_caps: %{daily_usd: 2, hourly_usd: 0.5}}) |> json_response(200)

      assert %{"error" => %{"spend_caps" => _}} =
               app |> patch("/api/v2/creator_keys/a", %{spend_caps: %{daily_usd: nil}}) |> json_response(422)
    end
  end

  describe "a person's cap covers all their Agents" do
    test "spend on one Agent counts toward a new one", %{app: app, conn: conn, account: account} do
      %{"data" => %{"token" => token}} =
        app |> post("/api/v2/creator_keys", %{name: "user-9", spend_caps: %{daily_usd: 1}}) |> json_response(201)

      user = as(conn, token)
      %{"data" => %{"id" => first}} = user |> post("/api/v2/agents", %{name: "First"}) |> json_response(201)
      %{"data" => %{"id" => second}} = user |> post("/api/v2/agents", %{name: "Second"}) |> json_response(201)

      subagent = create_subagent(account, %{agent_id: first})
      {:ok, run} = Norns.Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "message"})

      {:ok, _} =
        Norns.Runs.append_event(run, %{
          event_type: "llm_response",
          source: "worker",
          payload: %{"step" => 1, "model" => "claude-sonnet-5-5", "usage" => %{"input_tokens" => 100_000, "output_tokens" => 100_000}}
        })

      assert {:over, %{scope: :key, window: :daily}} = Norns.Agents.Control.check_budget(account.id, second)
    end
  end
end
