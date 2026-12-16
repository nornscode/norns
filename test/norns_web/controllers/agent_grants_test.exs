defmodule NornsWeb.AgentGrantsTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.Agents

  setup %{conn: conn} do
    account = create_account()
    %{conn: authenticated_conn(conn, account), account: account}
  end

  defp sub(name), do: %{"name" => name, "system_prompt" => "You are #{name}."}

  defp put_def(conn, agent, body), do: conn |> put("/api/v2/agents/#{agent}", body) |> json_response(200)

  defp with_doors(conn) do
    put_def(conn, "family", %{"subagents" => [sub("family-manager")]})

    put_def(conn, "sam", %{
      "subagents" => [sub("sam"), sub("sam-family")],
      "doors" => [%{"name" => "family", "subagent" => "sam-family"}]
    })
  end

  describe "doors in the definition" do
    test "are stored, shown and diffed", %{conn: conn, account: account} do
      %{"data" => data} = with_doors(conn)
      assert data["version"] == 1

      sam = Agents.get_agent_by_slug(account.id, "sam")
      assert Agents.Definition.doors(sam.id) == [%{"name" => "family", "subagent" => "sam-family"}]

      %{"data" => shown} = conn |> get("/api/v2/agents/sam/definition") |> json_response(200)
      assert shown["definition"]["doors"] == [%{"name" => "family", "subagent" => "sam-family"}]

      %{"data" => data} = put_def(conn, "sam", %{"subagents" => [sub("sam"), sub("sam-family")]})
      assert data["version"] == 2
      assert data["diff"]["doors_removed"] == ["family"]
    end

    test "must open on a declared subagent", %{conn: conn} do
      body = %{"subagents" => [sub("sam")], "doors" => [%{"name" => "family", "subagent" => "nobody"}]}
      assert %{"error" => %{"doors" => [msg]}} = conn |> put("/api/v2/agents/sam", body) |> json_response(422)
      assert msg =~ "undeclared subagent nobody"
    end

    test "a definition without doors stores none", %{conn: conn, account: account} do
      put_def(conn, "plain", %{"subagents" => [sub("plain")]})
      agent = Agents.get_agent_by_slug(account.id, "plain")
      refute Map.has_key?(Agents.Definition.latest(agent.id).definition, "doors")
    end
  end

  describe "grants" do
    test "create, list both ways, revoke", %{conn: conn} do
      with_doors(conn)

      assert %{"data" => %{"id" => id, "door" => "family", "from" => %{"slug" => "family"}, "to" => %{"slug" => "sam"}}} =
               conn |> post("/api/v2/agents/sam/grants", %{from: "family", door: "family"}) |> json_response(201)

      %{"data" => sam} = conn |> get("/api/v2/agents/sam/grants") |> json_response(200)
      assert sam["doors"] == [%{"name" => "family", "subagent" => "sam-family"}]
      assert [%{"id" => ^id}] = sam["incoming"]
      assert sam["outgoing"] == []

      %{"data" => family} = conn |> get("/api/v2/agents/family/grants") |> json_response(200)
      assert [%{"id" => ^id, "to" => %{"slug" => "sam"}}] = family["outgoing"]

      # Only the target's grants can be revoked through it.
      assert conn |> delete("/api/v2/agents/family/grants/#{id}") |> json_response(404)
      assert conn |> delete("/api/v2/agents/sam/grants/#{id}") |> response(204)
      assert conn |> get("/api/v2/agents/sam/grants") |> json_response(200) |> get_in(["data", "incoming"]) == []
    end

    test "only a declared door, another agent, and once", %{conn: conn} do
      with_doors(conn)

      assert %{"error" => %{"door" => [_]}} = conn |> post("/api/v2/agents/sam/grants", %{from: "family", door: "work"}) |> json_response(422)
      assert %{"error" => %{"from" => [_]}} = conn |> post("/api/v2/agents/sam/grants", %{from: "nobody", door: "family"}) |> json_response(422)
      assert %{"error" => %{"from" => [_]}} = conn |> post("/api/v2/agents/sam/grants", %{from: "sam", door: "family"}) |> json_response(422)

      assert conn |> post("/api/v2/agents/sam/grants", %{from: "family", door: "family"}) |> json_response(201)
      assert %{"error" => _} = conn |> post("/api/v2/agents/sam/grants", %{from: "family", door: "family"}) |> json_response(422)
    end

    test "a key that can't see the target can't grant at it", %{conn: conn, account: account} do
      with_doors(conn)
      family = Agents.get_agent_by_slug(account.id, "family")

      {:ok, key} = Norns.Accounts.create_api_key(account.id, %{name: "family-only", scope: %{"kind" => "api", "agents" => [family.slug]}})
      family_conn = build_conn() |> put_req_header("authorization", "Bearer #{key.token}") |> put_req_header("content-type", "application/json")

      assert family_conn |> post("/api/v2/agents/sam/grants", %{from: "family", door: "family"}) |> json_response(404)
    end
  end
end
