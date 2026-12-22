defmodule Norns.PersonCredentialsTest do
  @moduledoc "A person's own credential comes ahead of the account's, on their runs only."

  use NornsWeb.ConnCase, async: true

  alias Norns.{Accounts, Agents, Credentials}

  setup %{conn: conn} do
    account = create_account()
    {:ok, builder} = Agents.create_agent(account.id, %{name: "Builder"})
    {:ok, news} = Agents.create_agent(account.id, %{name: "News"})

    {:ok, app} =
      Accounts.create_api_key(account.id, %{
        name: "app",
        scope: %{"kind" => "api", "agents" => [builder.id], "acts_for_people" => true}
      })

    {:ok, plain} = Accounts.create_api_key(account.id, %{name: "plain", scope: %{"kind" => "api", "agents" => [builder.id]}})

    {:ok, shared} =
      Credentials.create_credential(%{"account_id" => account.id, "name" => "brave", "every_agent" => true, "hosts" => ["api.search.brave.com"]}, "account-key")

    %{account: account, builder: builder, news: news, shared: shared, app: as(conn, app.token), plain: as(conn, plain.token)}
  end

  defp as(conn, token), do: conn |> put_req_header("authorization", "Bearer #{token}") |> put_req_header("content-type", "application/json")

  defp person_task(person), do: %{run_id: 1, task_id: "t", caller: %{"kind" => "person", "id" => person}}

  defp secret_for(stand_ins, name) do
    {:ok, secret, _credential, _claims} = Credentials.resolve(stand_ins[name], "api.search.brave.com")
    secret
  end

  test "the app adds a user's own key; their runs use it, everyone else's use the account's", ctx do
    builder_id = ctx.builder.id

    %{"data" => %{"person" => "app:42", "agents" => [^builder_id]}} =
      ctx.app
      |> post("/api/v2/credentials", %{name: "brave", person: "42", hosts: ["api.search.brave.com"], secret: "dana-key"})
      |> json_response(201)

    mine = Credentials.stand_ins(ctx.account.id, ctx.builder.id, ["brave"], person_task("app:42"))
    assert secret_for(mine, "brave") == "dana-key"

    theirs = Credentials.stand_ins(ctx.account.id, ctx.builder.id, ["brave"], person_task("app:7"))
    assert secret_for(theirs, "brave") == "account-key"

    nobody = Credentials.stand_ins(ctx.account.id, ctx.builder.id, ["brave"], %{run_id: 1, task_id: "t"})
    assert secret_for(nobody, "brave") == "account-key"

    # A run that owns its subagent through a person owner uses theirs too.
    owned = Credentials.stand_ins(ctx.account.id, ctx.builder.id, ["brave"], %{run_id: 1, task_id: "t", owners: ["person:app:42"]})
    assert secret_for(owned, "brave") == "dana-key"
  end

  test "a person's key is not for an Agent it wasn't shared with, even one that names them its owner", ctx do
    ctx.app
    |> post("/api/v2/credentials", %{name: "brave", person: "42", hosts: ["api.search.brave.com"], secret: "dana-key"})
    |> json_response(201)

    theirs = Credentials.stand_ins(ctx.account.id, ctx.news.id, ["brave"], %{run_id: 1, task_id: "t", owners: ["person:app:42"]})
    assert secret_for(theirs, "brave") == "account-key"

    attrs = %{"account_id" => ctx.account.id, "name" => "x", "person" => "app:42", "hosts" => ["a.com"], "every_agent" => true}
    assert {:error, changeset} = Credentials.create_credential(attrs, "k")
    assert Keyword.has_key?(changeset.errors, :agents)
  end

  test "a person's credential alone is enough", ctx do
    {:ok, _} =
      Credentials.create_credential(
        %{"account_id" => ctx.account.id, "name" => "norns-build", "person" => "app:42", "agent_id" => ctx.builder.id, "hosts" => ["cloud.nornscode.com"]},
        "nrn_dana"
      )

    assert %{"norns-build" => _} = Credentials.stand_ins(ctx.account.id, ctx.builder.id, ["norns-build"], person_task("app:42"))
    assert %{} == Credentials.stand_ins(ctx.account.id, ctx.builder.id, ["norns-build"], person_task("app:7"))
  end

  test "a stand-in made for one person can't use another's credential", ctx do
    {:ok, dana} =
      Credentials.create_credential(
        %{"account_id" => ctx.account.id, "name" => "brave", "person" => "app:42", "agent_id" => ctx.news.id, "hosts" => ["api.search.brave.com"]},
        "dana-key"
      )

    claims = %{"c" => dana.id, "a" => ctx.account.id, "g" => ctx.news.id, "r" => 1, "t" => "t", "p" => "app:7"}
    forged = "nst_" <> Phoenix.Token.encrypt(NornsWeb.Endpoint, "norns credential stand-in", claims)
    assert {:error, :unknown_credential, _} = Credentials.resolve(forged, "api.search.brave.com")
  end

  test "names stay unique per person and among shared ones", ctx do
    attrs = %{"account_id" => ctx.account.id, "name" => "brave", "hosts" => ["api.search.brave.com"]}
    assert {:error, _} = Credentials.create_credential(attrs, "x")
    assert {:ok, _} = Credentials.create_credential(Map.put(attrs, "person", "app:1"), "x")
    assert {:error, cs} = Credentials.create_credential(Map.put(attrs, "person", "app:1"), "y")
    assert Keyword.has_key?(cs.errors, :name)
    assert {:ok, _} = Credentials.create_credential(Map.put(attrs, "person", "app:2"), "y")
    assert %{person: nil} = Credentials.get_credential(ctx.account.id, "brave")
  end

  test "the app lists and deletes only its own people's credentials", ctx do
    %{"data" => %{"id" => id}} =
      ctx.app |> post("/api/v2/credentials", %{name: "brave", person: "42", hosts: ["api.search.brave.com"], secret: "k"}) |> json_response(201)

    {:ok, other} =
      Credentials.create_credential(
        %{"account_id" => ctx.account.id, "name" => "brave", "person" => "other-app:42", "hosts" => ["api.search.brave.com"]},
        "k"
      )

    ids = ctx.app |> get("/api/v2/credentials") |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["id"])
    assert id in ids
    refute other.id in ids
    refute ctx.shared.id in ids

    assert ctx.app |> delete("/api/v2/credentials/#{other.id}") |> json_response(404)
    assert ctx.app |> delete("/api/v2/credentials/#{id}") |> response(204)
  end

  test "a key that doesn't act for people can't add a person's credential", ctx do
    assert %{"error" => "forbidden"} =
             ctx.plain
             |> post("/api/v2/credentials", %{name: "brave", person: "42", hosts: ["api.search.brave.com"], secret: "k"})
             |> json_response(403)
  end
end
