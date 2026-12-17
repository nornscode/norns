defmodule NornsWeb.CredentialStandInsTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.{Accounts, Agents, Credentials}

  setup %{conn: conn} do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    {:ok, other} = Agents.create_agent(account.id, %{name: "other", slug: "other"})

    create_subagent(account, %{
      agent_id: pls.id,
      model_config: %{"tools" => %{"credentials" => ["google"], "owners" => ["api:web", "person:owner-1"]}}
    })

    # Archived: its owner and credentials don't count.
    archived =
      create_subagent(account, %{
        agent_id: pls.id,
        model_config: %{"tools" => %{"credentials" => ["dropbox"], "owners" => ["person:someone"]}}
      })

    :ok = Norns.Subagents.archive(account.id, archived.id)

    for {name, agent_id} <- [{"google", pls.id}, {"dropbox", pls.id}, {"theirs", other.id}] do
      {:ok, _} =
        Credentials.create_credential(%{
          "account_id" => account.id,
          "agent_id" => agent_id,
          "name" => name,
          "oauth_provider" => "google",
          "hosts" => ["gmail.googleapis.com"]
        })
    end

    {:ok, key} =
      Accounts.create_api_key(account.id, %{name: "pls", scope: %{"kind" => "api", "agents" => [pls.id]}})

    scoped =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{scoped: scoped, account: account, pls: pls}
  end

  test "gives the first owner's stand-in, which the gateway swaps for their token", ctx do
    Application.put_env(:norns, :oauth_tokens, __MODULE__.FakeOAuth)
    on_exit(fn -> Application.delete_env(:norns, :oauth_tokens) end)

    NornsWeb.GatewayStub.set(fn conn ->
      Req.Test.json(conn, %{"authorization" => Plug.Conn.get_req_header(conn, "authorization")})
    end)

    data =
      ctx.scoped
      |> post("/api/v2/credentials/stand-ins", %{"credentials" => ["google"]})
      |> json_response(200)
      |> Map.fetch!("data")

    assert data["person"] == "owner-1"
    assert data["agent_id"] == ctx.pls.id
    assert %{"google" => "nst_" <> _ = token} = data["stand_ins"]

    body =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/gateway/gmail.googleapis.com/gmail/v1/users/me/profile")
      |> json_response(200)

    assert body["authorization"] == ["Bearer ya29.owner-1"]
  end

  test "refuses a credential no live subagent names, another Agent's, and a non-owner", ctx do
    for names <- [["dropbox"], ["theirs"], ["missing"], []] do
      assert ctx.scoped
             |> post("/api/v2/credentials/stand-ins", %{"credentials" => names})
             |> json_response(422)
    end

    assert %{"error" => %{"credentials" => [message]}} =
             ctx.scoped
             |> post("/api/v2/credentials/stand-ins", %{"credentials" => ["google"], "person" => "someone"})
             |> json_response(422)

    assert message =~ "doesn't own"

    assert ctx.scoped
           |> post("/api/v2/credentials/stand-ins", %{"credentials" => ["google"], "agent" => "other"})
           |> json_response(422)
  end

  test "no person owner: refused", ctx do
    {:ok, solo} = Agents.create_agent(ctx.account.id, %{name: "solo", slug: "solo"})

    create_subagent(ctx.account, %{
      agent_id: solo.id,
      model_config: %{"tools" => %{"credentials" => ["shared"], "owners" => ["api:web"]}}
    })

    {:ok, _} =
      Credentials.create_credential(%{
        "account_id" => ctx.account.id,
        "name" => "shared",
        "oauth_provider" => "google",
        "hosts" => ["gmail.googleapis.com"]
      })

    assert {:error, :no_owner, "shared"} = Credentials.outside_run_stand_ins(ctx.account.id, solo.id, ["shared"])
  end

  defmodule FakeOAuth do
    def token_for(_account_id, _agent_id, _provider, person, _identity), do: {:ok, "ya29.#{person}"}
  end
end
