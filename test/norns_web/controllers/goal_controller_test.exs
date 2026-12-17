defmodule NornsWeb.GoalControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.{Agents, Goals}

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account, %{name: "grower"})
    agent = Agents.get_agent(account.id, subagent.agent_id)
    %{conn: authenticated_conn(conn, account), account: account, subagent: subagent, agent: agent}
  end

  @body %{
    "subagent" => "grower",
    "title" => "Reach 1,000 followers",
    "target" => "1,000 followers by the deadline",
    "metric" => %{"name" => "followers", "target" => 1000},
    "budget_usd" => 150,
    "milestones" => [%{"title" => "First 100", "check" => "followers >= 100"}]
  }

  test "create, list, show, update and read the log", %{conn: conn, agent: agent} do
    %{"data" => goal} = conn |> post("/api/v2/agents/#{agent.slug}/goals", @body) |> json_response(201)
    assert goal["status"] == "active"
    assert goal["budget"] == %{"usd" => 150.0, "spent_usd" => 0.0}
    assert goal["spent_usd"] == "0.0000"
    assert [%{"title" => "First 100", "status" => "pending"}] = goal["milestones"]

    %{"data" => [listed]} = conn |> get("/api/v2/agents/#{agent.slug}/goals") |> json_response(200)
    assert listed["id"] == goal["id"]
    %{"data" => []} = conn |> get("/api/v2/agents/#{agent.slug}/goals?status=done") |> json_response(200)

    %{"data" => updated} =
      conn
      |> patch("/api/v2/agents/#{agent.slug}/goals/#{goal["id"]}", %{"status" => "paused", "add_milestones" => [%{"title" => "First 500"}]})
      |> json_response(200)

    assert updated["status"] == "paused"
    assert length(updated["milestones"]) == 2

    %{"data" => entries} = conn |> get("/api/v2/agents/#{agent.slug}/goals/#{goal["id"]}/entries") |> json_response(200)
    assert Enum.map(entries, & &1["kind"]) |> Enum.sort() == ["created", "milestone", "status"]
    assert Enum.all?(entries, &(&1["by"] == "test"))
  end

  test "public turns the page on and off", %{conn: conn, agent: agent} do
    %{"data" => goal} = conn |> post("/api/v2/agents/#{agent.slug}/goals", Map.put(@body, "public_tools", ["x_post"])) |> json_response(201)
    assert goal["public_path"] == nil
    assert goal["public_tools"] == ["x_post"]

    url = "/api/v2/agents/#{agent.slug}/goals/#{goal["id"]}"
    %{"data" => on} = conn |> patch(url, %{"public" => true}) |> json_response(200)
    assert "/g/" <> _ = on["public_path"]
    %{"data" => again} = conn |> patch(url, %{"public" => true}) |> json_response(200)
    assert again["public_path"] == on["public_path"]
    %{"data" => tools} = conn |> patch(url, %{"public_tools" => ["x_post", "x_profile"]}) |> json_response(200)
    assert tools["public_tools"] == ["x_post", "x_profile"]
    %{"data" => off} = conn |> patch(url, %{"public" => false}) |> json_response(200)
    assert off["public_path"] == nil
  end

  test "refuses a subagent outside the Agent, and a second open goal", %{conn: conn, account: account, agent: agent} do
    create_subagent(account, %{name: "stranger", agent_id: Agents.default_agent!(account.id).id |> then(fn id -> other_agent(account, id) end)})

    assert %{"error" => "subagent \"stranger\" not found" <> _} =
             conn |> post("/api/v2/agents/#{agent.slug}/goals", Map.put(@body, "subagent", "stranger")) |> json_response(422)

    conn |> post("/api/v2/agents/#{agent.slug}/goals", @body) |> json_response(201)
    assert %{"error" => err} = conn |> post("/api/v2/agents/#{agent.slug}/goals", @body) |> json_response(422)
    assert err =~ "already has an open goal"
  end

  test "a goal of another Agent is not found", %{conn: conn, account: account, subagent: s} do
    {:ok, goal} = Goals.create_goal(account.id, s, Map.delete(@body, "subagent"))
    {:ok, other} = Agents.create_agent(account.id, %{"slug" => "other", "name" => "Other"})
    assert conn |> get("/api/v2/agents/#{other.slug}/goals/#{goal.id}") |> json_response(404)
  end

  test "decide approves or sends back a milestone", %{conn: conn, account: account, subagent: s, agent: agent} do
    {:ok, goal} = Goals.create_goal(account.id, s, Map.delete(@body, "subagent"))
    [m] = goal.milestones
    Norns.Repo.update!(Ecto.Changeset.change(m, status: "awaiting_approval"))
    path = "/api/v2/agents/#{agent.slug}/goals/#{goal.id}/milestones/#{m.id}/decide"

    %{"data" => data} = conn |> post(path, %{"approve" => false, "note" => "Not yet"}) |> json_response(200)
    assert [%{"status" => "pending", "check_result" => "Not yet"}] = data["milestones"]
    assert %{"error" => "milestone is pending" <> _} = conn |> post(path, %{"approve" => true}) |> json_response(422)
  end

  defp other_agent(account, _default) do
    {:ok, other} = Agents.create_agent(account.id, %{"slug" => "elsewhere", "name" => "Elsewhere"})
    other.id
  end
end
