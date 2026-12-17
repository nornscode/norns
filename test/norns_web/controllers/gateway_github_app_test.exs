defmodule NornsWeb.GatewayGitHubAppTest do
  use NornsWeb.ConnCase, async: true

  alias Norns.{Agents, Credentials, Runs}
  alias Norns.Credentials.GitHubApp

  @key :public_key.generate_key({:rsa, 2048, 65_537})
  @pem :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, @key)])

  setup do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    subagent = create_subagent(account, %{agent_id: pls.id})

    {:ok, run} =
      Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, status: "running", trigger_type: "message"})

    {:ok, app} =
      Credentials.create_credential(
        %{"account_id" => account.id, "agent_id" => pls.id, "name" => "github-app", "kind" => "github_app",
          "app_id" => "4242"},
        @pem
      )

    %{account: account, pls: pls, run: run, app: app}
  end

  defp errors_on(changeset),
    do: Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

  defp stand_in(ctx, settings) do
    %{"github-app" => token} =
      Credentials.stand_ins(ctx.account.id, ctx.pls.id, ["github-app"], %{
        run_id: ctx.run.id,
        task_id: "t1",
        caller: %{},
        settings: settings
      })

    token
  end

  # GitHub: the App's installation and token endpoints, and the API itself.
  defp github(test_pid) do
    NornsWeb.GatewayStub.set(fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      auth = conn |> Plug.Conn.get_req_header("authorization") |> List.first()

      case {conn.method, conn.request_path} do
        {"GET", "/repos/acme/app/installation"} ->
          send(test_pid, {:installation, auth})
          Req.Test.json(conn, %{"id" => 77})

        {"GET", "/repos/" <> _ = path} when binary_part(path, byte_size(path) - 13, 13) == "/installation" ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})

        {"POST", "/app/installations/77/access_tokens"} ->
          send(test_pid, {:minted, Jason.decode!(body), auth})

          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{"token" => "ghs_minted", "expires_at" => DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()})

        {_, path} ->
          Req.Test.json(conn, %{"path" => path, "query" => conn.query_string, "authorization" => auth})
      end
    end)
  end

  test "creating one needs the App ID and a private key; hosts are GitHub's API", ctx do
    assert ctx.app.kind == "github_app"
    assert ctx.app.hosts == ["api.github.com"]

    {:error, changeset} =
      Credentials.create_credential(
        %{"account_id" => ctx.account.id, "name" => "x", "kind" => "github_app", "app_id" => "1"},
        "not a key"
      )

    assert %{secret: [_]} = errors_on(changeset)

    {:error, changeset} =
      Credentials.create_credential(%{"account_id" => ctx.account.id, "name" => "y", "kind" => "github_app"}, @pem)

    assert %{app_id: [_]} = errors_on(changeset)

    {:error, changeset} =
      Credentials.create_credential(
        %{"account_id" => ctx.account.id, "name" => "z", "kind" => "github_app", "app_id" => "1",
          "hosts" => ["evil.example"]},
        @pem
      )

    assert %{hosts: [_]} = errors_on(changeset)
  end

  test "mints a token for the request's repository, signed by the App, and caches it", ctx do
    github(self())
    token = stand_in(ctx, %{"repos" => ["Acme/App"]})

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/repos/acme/app/pulls")
    assert json_response(conn, 200)["authorization"] == "Bearer ghs_minted"

    assert_received {:installation, "Bearer " <> jwt}
    assert_received {:minted, %{"repositories" => ["app"]}, "Bearer " <> ^jwt}
    [header, payload, signature] = String.split(jwt, ".")
    assert %{"alg" => "RS256"} = header |> Base.url_decode64!(padding: false) |> Jason.decode!()
    assert %{"iss" => "4242"} = payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
    public = {:RSAPublicKey, elem(@key, 2), elem(@key, 3)}
    assert :public_key.verify(header <> "." <> payload, :sha256, Base.url_decode64!(signature, padding: false), public)

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/repos/acme/app/issues")
    assert json_response(conn, 200)["authorization"] == "Bearer ghs_minted"
    refute_received {:minted, _, _}
  end

  test "refuses a repository outside the settings, whatever the request names", ctx do
    github(self())
    token = stand_in(ctx, %{"repos" => ["acme/app"]})

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/repos/acme/secret/pulls")
    assert json_response(conn, 403)["error"]["code"] == "repo_not_in_scope"

    # A search smuggling a second repo: qualifier in.
    q = URI.encode_query(%{"q" => "bug repo:acme/secret repo:acme/app"})
    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/search/issues?#{q}")
    assert json_response(conn, 403)["error"]["code"] == "repo_not_in_scope"

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/user/repos")
    assert json_response(conn, 403)["error"]["code"] == "no_repo_in_request"

    refute_received {:minted, _, _}
    denied = Enum.filter(Runs.list_events(ctx.run.id), &(&1.event_type == "credential_used"))
    assert length(denied) == 3
  end

  test "a search within scope is minted for its repositories", ctx do
    github(self())
    token = stand_in(ctx, %{"repos" => ["acme/app"]})
    q = URI.encode_query(%{"q" => "flaky repo:acme/app"})

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/search/code?#{q}")
    assert json_response(conn, 200)["authorization"] == "Bearer ghs_minted"
  end

  test "no repos in settings: nothing at all", ctx do
    github(self())

    for settings <- [%{}, nil] do
      token = stand_in(ctx, settings)
      conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/repos/acme/app")
      assert json_response(conn, 403)["error"]["code"] == "no_repo_scope"
    end
  end

  test "the App not installed on the repository", ctx do
    github(self())
    token = stand_in(ctx, %{"repos" => ["other/thing"]})

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/gateway/api.github.com/repos/other/thing")
    assert json_response(conn, 403)["error"]["code"] == "not_installed"
  end

  test "rotating the key keeps the App ID", ctx do
    {:ok, rotated} = Credentials.update_credential(ctx.app, %{}, @pem)
    assert rotated.kind == "github_app"
    {:ok, %{"app_id" => "4242"}} = Norns.Connections.Vault.decrypt(rotated.secret)
  end

  test "request_repos reads paths and search qualifiers" do
    assert GitHubApp.request_repos("repos/Acme/App/pulls/1", "") == ["acme/app"]
    assert GitHubApp.request_repos("search/issues", "q=x+repo%3Aa%2Fb+repo%3A%22c%2Fd%22") == ["a/b", "c/d"]
    assert GitHubApp.request_repos("search/issues", "q=x") == []
    assert GitHubApp.request_repos("user", "") == []
  end
end
