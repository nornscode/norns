defmodule NornsWeb.OAuthControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.{Accounts, Agents, OAuth}

  setup %{conn: conn} do
    Norns.OAuthStub.install()
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    {:ok, other} = Agents.create_agent(account.id, %{name: "other", slug: "other"})

    {:ok, key} =
      Accounts.create_api_key(account.id, %{
        name: "p",
        scope: %{"kind" => "api", "agents" => [pls.id]}
      })

    scoped =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{
      conn: conn,
      admin: authenticated_conn(conn, account),
      scoped: scoped,
      account: account,
      pls: pls,
      other: other
    }
  end

  defp google(ctx, agent_id \\ nil) do
    {:ok, p} =
      OAuth.create_provider(
        %{
          account_id: ctx.account.id,
          agent_id: agent_id,
          name: "google",
          preset: "google",
          client_id: "cid",
          token_url: "http://localhost/token",
          userinfo_url: "http://localhost/userinfo"
        },
        "shh"
      )

    p
  end

  test "an app is registered from a preset; its secret is never returned", ctx do
    body =
      ctx.admin
      |> post("/api/v2/oauth/providers", %{
        "preset" => "google",
        "client_id" => "cid",
        "client_secret" => "shh"
      })
      |> json_response(201)

    assert body["data"]["name"] == "google"
    assert body["data"]["authorize_url"] =~ "accounts.google.com"
    assert body["data"]["client_secret_set"] == true
    assert body["data"]["redirect_uri"] == "https://norns.test/oauth/callback"
    refute inspect(body) =~ "shh"
  end

  test "a narrower key sees and makes only its own Agent's apps", ctx do
    google(ctx)

    assert %{"data" => []} = ctx.scoped |> get("/api/v2/oauth/providers") |> json_response(200)

    body =
      ctx.scoped
      |> post("/api/v2/oauth/providers", %{
        "preset" => "github",
        "client_id" => "c",
        "agent" => "pls"
      })
      |> json_response(201)

    assert body["data"]["agent_id"] == ctx.pls.id
  end

  test "the sign-in page names the person; go redirects; callback connects", ctx do
    provider = google(ctx)

    "https://norns.test" <> path =
      OAuth.sign_in_link(
        ctx.account.id,
        ctx.pls.id,
        provider,
        %{"id" => "slack-acme:U1", "name" => "Dana"},
        nil
      )

    html = ctx.conn |> get(path) |> html_response(200)
    assert html =~ "Connect your Google account"
    assert html =~ "Dana"
    assert html =~ "slack-acme:U1"
    assert html =~ "pls"

    assert path =~ ~r"^/s/[2-9a-zA-Z]{10}$"
    to = ctx.conn |> get(path <> "/go") |> redirected_to(302)
    assert ctx.conn |> get(path <> "/go") |> html_response(400) =~ "already used"
    assert to =~ "https://accounts.google.com/o/oauth2/v2/auth?"
    state = to |> URI.parse() |> Map.get(:query) |> URI.decode_query() |> Map.fetch!("state")

    html =
      ctx.conn
      |> get("/oauth/callback", %{"state" => state, "code" => "good"})
      |> html_response(200)

    assert html =~ "Google connected"
    assert html =~ "dana@example.com"

    grants = ctx.admin |> get("/api/v2/oauth/grants") |> json_response(200)

    assert [
             %{
               "person_id" => "slack-acme:U1",
               "identity" => "dana@example.com",
               "agent" => "pls",
               "provider" => "google"
             } = g
           ] = grants["data"]

    refute inspect(grants) =~ "access-1"

    assert ctx.admin |> delete("/api/v2/oauth/grants/#{g["id"]}") |> response(204)

    assert {:error, :not_connected, _link} =
             OAuth.token_for(ctx.account.id, ctx.pls.id, "google", "slack-acme:U1")
  end

  test "a bad link or a cancelled consent connects nothing", ctx do
    assert ctx.conn |> get("/s/nope") |> html_response(400) =~ "not valid"

    assert ctx.conn
           |> get("/oauth/callback", %{"state" => "x", "error" => "access_denied"})
           |> html_response(400) =~ "cancelled"

    assert ctx.conn
           |> get("/oauth/callback", %{"state" => "x", "code" => "good"})
           |> html_response(400) =~ "not valid"
  end

  test "an app kept to one Agent isn't used by another", ctx do
    google(ctx, ctx.other.id)
    assert OAuth.provider_for(ctx.account.id, ctx.pls.id, "google") == nil
    assert OAuth.provider_for(ctx.account.id, ctx.other.id, "google")
  end
end
