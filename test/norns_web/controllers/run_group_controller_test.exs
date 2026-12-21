defmodule NornsWeb.RunGroupControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.{Agents, Runs}

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account, %{name: "worker"})
    agent = Agents.get_agent(account.id, subagent.agent_id)
    %{conn: authenticated_conn(conn, account), account: account, subagent: subagent, agent: agent}
  end

  test "create, list, show, update, runs, close and cancel", %{conn: conn, account: account, subagent: subagent, agent: agent} do
    base = "/api/v2/agents/#{agent.slug}/groups"

    %{"data" => group} =
      conn |> post(base, %{"name" => "po-chase", "budget_usd" => 25, "metadata" => %{"swarm" => "s1"}}) |> json_response(201)

    assert group["status"] == "open"
    assert group["budget_usd"] == "25"
    assert group["spent_usd"] == "0.0000"
    assert group["runs"] == %{}
    assert group["created_by"] == "test"

    %{"data" => [listed]} = conn |> get(base) |> json_response(200)
    assert listed["id"] == group["id"]

    {:ok, run} =
      Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "external", status: "running", group_id: group["id"]})

    %{"data" => shown} = conn |> get("#{base}/#{group["id"]}") |> json_response(200)
    assert shown["runs"] == %{"running" => 1}

    %{"data" => [listed_run]} = conn |> get("#{base}/#{group["id"]}/runs") |> json_response(200)
    assert listed_run["id"] == run.id
    assert listed_run["group_id"] == group["id"]

    %{"data" => [filtered]} = conn |> get("/api/v2/runs?group_id=#{group["id"]}") |> json_response(200)
    assert filtered["id"] == run.id

    %{"data" => updated} = conn |> patch("#{base}/#{group["id"]}", %{"budget_usd" => 50}) |> json_response(200)
    assert updated["budget_usd"] == "50"

    %{"data" => closed} = conn |> post("#{base}/#{group["id"]}/close") |> json_response(200)
    assert closed["status"] == "closed"

    %{"data" => cancelled} = conn |> post("#{base}/#{group["id"]}/cancel") |> json_response(200)
    assert cancelled["status"] == "cancelled"
    assert Runs.get_run!(run.id).status == "failed"
  end

  test "a message naming a group starts its run in it; a closed group refuses", %{conn: conn, subagent: subagent, agent: agent} do
    %{"data" => group} = conn |> post("/api/v2/agents/#{agent.slug}/groups", %{}) |> json_response(201)

    Norns.TestWorker.LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

    %{"run_id" => run_id} =
      conn |> post("/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hi", "group_id" => group["id"]}) |> json_response(202)

    assert Runs.get_run!(run_id).group_id == group["id"]

    conn |> post("/api/v2/agents/#{agent.slug}/groups/#{group["id"]}/close") |> json_response(200)

    assert %{"error" => "group_closed"} =
             conn |> post("/api/v2/subagents/#{subagent.id}/messages", %{"content" => "again", "group_id" => group["id"]}) |> json_response(409)
  end

  test "a group of another Agent is refused", %{conn: conn, account: account, subagent: subagent} do
    {:ok, other} = Agents.create_agent(account.id, %{name: "Other"})
    {:ok, group} = Norns.Runs.Groups.create_group(other, %{})

    assert %{"error" => %{"group_id" => _}} =
             conn |> post("/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hi", "group_id" => group.id}) |> json_response(422)

    conn |> get("/api/v2/agents/#{Agents.get_agent(account.id, subagent.agent_id).slug}/groups/#{group.id}") |> json_response(404)
  end

  test "a bad budget is refused", %{conn: conn, agent: agent} do
    assert %{"error" => error} = conn |> post("/api/v2/agents/#{agent.slug}/groups", %{"budget_usd" => -1}) |> json_response(422)
    assert error =~ "budget_usd"
  end
end
