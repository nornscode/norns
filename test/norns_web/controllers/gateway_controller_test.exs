defmodule NornsWeb.GatewayControllerTest do
  use NornsWeb.ConnCase, async: true

  alias Norns.{Agents, Credentials, Runs}

  setup do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    {:ok, other} = Agents.create_agent(account.id, %{name: "other", slug: "other"})
    subagent = create_subagent(account, %{agent_id: pls.id})

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        subagent_id: subagent.id,
        status: "running",
        trigger_type: "message"
      })

    {:ok, github} =
      Credentials.create_credential(
        %{"account_id" => account.id, "agent_id" => pls.id, "name" => "github", "hosts" => ["api.github.com"]},
        "ghp_real_secret"
      )

    %{account: account, pls: pls, other: other, run: run, github: github}
  end

  defp stand_in(ctx, names \\ ["github"], caller \\ %{}) do
    Credentials.stand_ins(ctx.account.id, ctx.pls.id, names, %{run_id: ctx.run.id, task_id: "t1", caller: caller})
  end

  defp echo_upstream do
    NornsWeb.GatewayStub.set(fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      conn
      |> Plug.Conn.put_resp_header("x-upstream", "yes")
      |> Req.Test.json(%{
        "host" => conn.host,
        "path" => conn.request_path,
        "query" => conn.query_string,
        "method" => conn.method,
        "authorization" => Plug.Conn.get_req_header(conn, "authorization"),
        "cookie" => Plug.Conn.get_req_header(conn, "cookie"),
        "body" => body
      })
    end)
  end

  test "swaps the stand-in for the secret, forwards, and records the call on the run", ctx do
    echo_upstream()
    %{"github" => token} = stand_in(ctx)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("cookie", "_norns_key=dashboard-session")
      |> put_req_header("content-type", "application/json")
      |> post("/gateway/api.github.com/repos/acme/app/issues?state=open", ~s({"title":"hi"}))

    body = json_response(conn, 200)
    assert get_resp_header(conn, "x-upstream") == ["yes"]
    assert body["host"] == "api.github.com"
    assert body["path"] == "/repos/acme/app/issues"
    assert body["query"] == "state=open"
    assert body["method"] == "POST"
    assert body["authorization"] == ["Bearer ghp_real_secret"]
    assert body["cookie"] == []
    assert body["body"] == ~s({"title":"hi"})

    [event] = Enum.filter(Runs.list_events(ctx.run.id), &(&1.event_type == "credential_used"))
    assert event.payload["credential"] == "github"
    assert event.payload["host"] == "api.github.com"
    assert event.payload["path"] == "/repos/acme/app/issues"
    assert event.payload["status"] == 200
    assert event.payload["task_id"] == "t1"
    refute inspect(event.payload) =~ "ghp_real_secret"
    assert Credentials.get_credential(ctx.account.id, "github").last_used_at
  end

  test "substitutes in the query string and inside Basic auth", ctx do
    echo_upstream()
    %{"github" => token} = stand_in(ctx)
    basic = Base.encode64("x-access-token:" <> token)

    body =
      build_conn()
      |> put_req_header("authorization", "Basic " <> basic)
      |> get("/gateway/api.github.com/user?access_token=#{token}")
      |> json_response(200)

    assert body["query"] == "access_token=ghp_real_secret"
    assert body["method"] == "GET"
    assert body["body"] == ""
    assert body["authorization"] == ["Basic " <> Base.encode64("x-access-token:ghp_real_secret")]
  end

  test "refuses a host the credential is not for, and logs the refusal", ctx do
    %{"github" => token} = stand_in(ctx)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/gateway/evil.example.com/steal")

    assert %{"error" => %{"code" => "host_not_allowed"}} = json_response(conn, 403)
    assert get_resp_header(conn, "x-norns-gateway-error") == ["host_not_allowed"]

    [event] = Enum.filter(Runs.list_events(ctx.run.id), &(&1.event_type == "credential_used"))
    assert event.payload["denied"] == "host_not_allowed"
    assert event.payload["host"] == "evil.example.com"
  end

  test "is not an open proxy: a request with no stand-in is refused" do
    conn = get(build_conn(), "/gateway/api.github.com/user")
    assert %{"error" => %{"code" => "no_stand_in"}} = json_response(conn, 401)
  end

  test "a forged or tampered stand-in is refused" do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer nst_SFMyNTY.forged")
      |> get("/gateway/api.github.com/user")

    assert %{"error" => %{"code" => "invalid"}} = json_response(conn, 401)
  end

  test "deleting the credential stops its stand-ins on the next request", ctx do
    echo_upstream()
    %{"github" => token} = stand_in(ctx)
    authed = fn -> put_req_header(build_conn(), "authorization", "Bearer #{token}") end

    assert json_response(get(authed.(), "/gateway/api.github.com/user"), 200)

    {:ok, _} = Credentials.delete_credential(ctx.github)

    assert %{"error" => %{"code" => "unknown_credential"}} =
             json_response(get(authed.(), "/gateway/api.github.com/user"), 401)
  end

  test "rotating the secret takes effect on the next request", ctx do
    echo_upstream()
    %{"github" => token} = stand_in(ctx)
    {:ok, _} = Credentials.update_credential(ctx.github, %{}, "ghp_rotated")

    body =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/gateway/api.github.com/user")
      |> json_response(200)

    assert body["authorization"] == ["Bearer ghp_rotated"]
  end

  test "upstream errors come back as they are, with no gateway marker", ctx do
    NornsWeb.GatewayStub.set(fn conn ->
      conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})
    end)

    %{"github" => token} = stand_in(ctx)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/gateway/api.github.com/nope")

    assert json_response(conn, 404) == %{"message" => "Not Found"}
    assert get_resp_header(conn, "x-norns-gateway-error") == []
  end

  test "an OAuth credential needs a person on the run", ctx do
    {:ok, _} =
      Credentials.create_credential(%{
        "account_id" => ctx.account.id,
        "name" => "google",
        "agent_id" => ctx.pls.id,
        "oauth_provider" => "google",
        "hosts" => ["www.googleapis.com"]
      })

    %{"google" => token} = stand_in(ctx, ["google"])

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/gateway/www.googleapis.com/calendar/v3/users/me/calendarList")

    assert %{"error" => %{"code" => "no_person"}} = json_response(conn, 403)
  end

  test "an OAuth credential uses the calling person's own token", ctx do
    Application.put_env(:norns, :oauth_tokens, NornsWeb.GatewayControllerTest.FakeOAuth)
    on_exit(fn -> Application.delete_env(:norns, :oauth_tokens) end)
    echo_upstream()

    {:ok, _} =
      Credentials.create_credential(%{
        "account_id" => ctx.account.id,
        "name" => "google",
        "agent_id" => ctx.pls.id,
        "oauth_provider" => "google",
        "hosts" => ["www.googleapis.com"]
      })

    caller = %{"kind" => "person", "id" => "slack-acme:U1"}
    %{"google" => token} = stand_in(ctx, ["google"], caller)

    body =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/gateway/www.googleapis.com/calendar/v3/users/me/calendarList")
      |> json_response(200)

    assert body["authorization"] == ["Bearer ya29.slack-acme:U1.google"]

    # One of the person's other accounts, by email; the header stays here.
    body =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("x-norns-account", "work@acme.test")
      |> get("/gateway/www.googleapis.com/calendar/v3/users/me/calendarList")
      |> json_response(200)

    assert body["authorization"] == ["Bearer ya29.work"]

    assert %{"error" => %{"code" => "no_such_account"}} =
             build_conn()
             |> put_req_header("authorization", "Bearer #{token}")
             |> put_req_header("x-norns-account", "nobody@acme.test")
             |> get("/gateway/www.googleapis.com/calendar/v3/users/me/calendarList")
             |> json_response(404)

    %{"google" => stranger} = stand_in(ctx, ["google"], %{"kind" => "person", "id" => "slack-acme:U9"})

    assert %{"error" => %{"code" => "not_connected", "connect_url" => "https://norns.test/s/abc"}} =
             build_conn()
             |> put_req_header("authorization", "Bearer #{stranger}")
             |> get("/gateway/www.googleapis.com/calendar/v3/users/me/calendarList")
             |> json_response(401)

    # A sign-in that stopped working comes back with a link to sign in again.
    %{"google" => lapsed} = stand_in(ctx, ["google"], %{"kind" => "person", "id" => "slack-acme:U8"})

    assert %{"error" => %{"code" => "sign_in_expired", "connect_url" => "https://norns.test/s/again", "message" => message}} =
             build_conn()
             |> put_req_header("authorization", "Bearer #{lapsed}")
             |> get("/gateway/www.googleapis.com/calendar/v3/users/me/calendarList")
             |> json_response(401)

    assert message =~ "sign in again"
  end

  test "_accounts lists the person's signed-in accounts and a link to add one", ctx do
    {:ok, provider} =
      Norns.OAuth.create_provider(
        %{account_id: ctx.account.id, name: "google", preset: "google", client_id: "cid"},
        "shh"
      )

    for {identity, status} <- [{"dana@acme.test", "active"}, {"dana@home.test", "error"}] do
      %Norns.OAuth.Grant{}
      |> Norns.OAuth.Grant.changeset(%{
        account_id: ctx.account.id,
        agent_id: ctx.pls.id,
        provider_id: provider.id,
        person_id: "slack-acme:U1",
        identity: identity,
        status: status
      })
      |> Norns.Repo.insert!()
    end

    {:ok, _} =
      Credentials.create_credential(%{
        "account_id" => ctx.account.id,
        "name" => "google",
        "agent_id" => ctx.pls.id,
        "oauth_provider" => "google",
        "hosts" => ["www.googleapis.com"]
      })

    %{"google" => token, "github" => github} =
      stand_in(ctx, ["google", "github"], %{"kind" => "person", "id" => "slack-acme:U1"})

    body =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/gateway/_accounts")
      |> json_response(200)

    assert body["credential"] == "google"
    assert [%{"identity" => "dana@acme.test", "status" => "active", "default" => true},
            %{"identity" => "dana@home.test", "status" => "error", "default" => false}] = body["accounts"]
    assert body["connect_url"] =~ "/s/"

    assert %{"error" => %{"code" => "not_oauth"}} =
             build_conn()
             |> put_req_header("authorization", "Bearer #{github}")
             |> get("/gateway/_accounts")
             |> json_response(400)

    assert build_conn() |> get("/gateway/_accounts") |> json_response(401)
  end

  defmodule FakeOAuth do
    def token_for(_account_id, _agent_id, provider, "slack-acme:U1", nil), do: {:ok, "ya29.slack-acme:U1.#{provider}"}
    def token_for(_account_id, _agent_id, _provider, "slack-acme:U1", "work@acme.test"), do: {:ok, "ya29.work"}
    def token_for(_account_id, _agent_id, _provider, "slack-acme:U1", _other), do: {:error, :no_such_account}
    def token_for(_account_id, _agent_id, _provider, "slack-acme:U8", _identity), do: {:error, :sign_in_expired, "https://norns.test/s/again"}
    def token_for(_account_id, _agent_id, _provider, _person, _identity), do: {:error, :not_connected, "https://norns.test/s/abc"}
  end

  test "an Agent's model key swaps in x-api-key and does not log every call on the run", ctx do
    NornsWeb.GatewayStub.set(fn conn ->
      Req.Test.json(conn, %{"x-api-key" => Plug.Conn.get_req_header(conn, "x-api-key"), "path" => conn.request_path})
    end)

    {:ok, _} = Norns.Agents.ModelKeys.save_key(ctx.pls, "anthropic", "sk-ant-real")
    %{"key" => key} = Norns.Agents.ModelKeys.for_task(ctx.account.id, ctx.pls.id, "claude-sonnet-5-5", ctx.run.id)

    conn =
      build_conn()
      |> put_req_header("x-api-key", key)
      |> put_req_header("content-type", "application/json")
      |> post("/gateway/api.anthropic.com/v1/messages", ~s({"model":"claude-sonnet-5-5"}))

    assert %{"x-api-key" => ["sk-ant-real"], "path" => "/v1/messages"} = json_response(conn, 200)
    assert Runs.list_events(ctx.run.id) |> Enum.filter(&(&1.event_type == "credential_used")) == []
    assert Credentials.get_credential(ctx.account.id, "pls-anthropic-key").last_used_at
  end
end
