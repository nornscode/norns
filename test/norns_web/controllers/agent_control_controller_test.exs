defmodule NornsWeb.AgentControlControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.Agents

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account)
    agent = Agents.default_agent!(account.id)
    %{conn: authenticated_conn(conn, account), account: account, subagent: subagent, agent: agent}
  end

  test "pause and resume an Agent", %{conn: conn, agent: agent, subagent: subagent} do
    data = json_response(post(conn, "/api/v2/agents/#{agent.slug}/pause"), 200)["data"]
    assert data["paused"] == true
    assert data["paused_reason"] == "manual"

    refused = post(conn, "/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hi"})
    assert json_response(refused, 409)["error"] == "agent_paused"

    data = json_response(post(conn, "/api/v2/agents/#{agent.slug}/resume"), 200)["data"]
    assert data["paused"] == false
    assert data["paused_at"] == nil
  end

  test "set and clear spend caps; read spend", %{conn: conn, agent: agent} do
    data = json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"spend_caps" => %{"hourly_usd" => "2.5", "daily_usd" => 20}}), 200)["data"]
    assert data["spend_caps"] == %{"hourly_usd" => "2.5", "daily_usd" => "20"}

    data = json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"spend_caps" => %{"hourly_usd" => nil}}), 200)["data"]
    assert data["spend_caps"] == %{"hourly_usd" => nil, "daily_usd" => "20"}

    assert %{"error" => %{"daily_cap_usd" => _}} =
             json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"spend_caps" => %{"daily_usd" => -1}}), 422)

    spend = json_response(get(conn, "/api/v2/agents/#{agent.slug}/spend"), 200)["data"]
    assert spend["paused"] == false
    assert Decimal.equal?(Decimal.new(spend["hourly"]["spent_usd"]), 0)
    assert spend["hourly"]["cap_usd"] == nil
    assert spend["daily"]["cap_usd"] == "20"
  end

  test "set who serves an Agent's runs", %{conn: conn, agent: agent} do
    assert json_response(get(conn, "/api/v2/agents/#{agent.slug}"), 200)["data"]["workers"] == "own"

    data = json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"workers" => "shared"}), 200)["data"]
    assert data["workers"] == "shared"

    assert %{"error" => %{"workers" => _}} = json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"workers" => "anyone"}), 422)

    data = json_response(post(conn, "/api/v2/agents", %{"name" => "Built", "workers" => "shared"}), 201)["data"]
    assert data["workers"] == "shared"
  end

  test "name an Agent's own model key", %{conn: conn, account: account, agent: agent} do
    {:ok, _} =
      Norns.Credentials.create_credential(
        %{"account_id" => account.id, "name" => "anthropic-key", "agent_id" => agent.id, "hosts" => ["api.anthropic.com"]},
        "sk-ant-real"
      )

    data = json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"model_keys" => %{"anthropic" => "anthropic-key"}}), 200)["data"]
    assert data["model_keys"] == %{"anthropic" => "anthropic-key"}

    assert %{"error" => %{"model_keys" => [msg]}} =
             json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"model_keys" => %{"openai" => "anthropic-key"}}), 422)

    assert msg =~ "api.openai.com"

    data = json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"model_keys" => %{"anthropic" => nil}}), 200)["data"]
    assert data["model_keys"] == %{}
  end

  test "renaming still works beside caps", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Ops"})
    data = json_response(patch(conn, "/api/v2/agents/#{agent.slug}", %{"name" => "Ops 2", "spend_caps" => %{"daily_usd" => "5"}}), 200)["data"]
    assert data["name"] == "Ops 2"
    assert data["spend_caps"]["daily_usd"] == "5"
  end

  test "a paused Agent's hook delivery is accepted and held", %{account: account, subagent: subagent, agent: agent} do
    {:ok, hook} = Norns.Hooks.create_hook(%{account_id: account.id, subagent_id: subagent.id, name: "inbox"})
    {:ok, _} = Norns.Agents.Control.pause(agent)

    resp = post(Phoenix.ConnTest.build_conn(), "/api/v2/hooks/#{hook.token}", %{"a" => 1})
    assert json_response(resp, 202) == %{"status" => "held", "run_id" => nil}
  end

  test "pausing needs a key that can see the Agent", %{conn: conn} do
    other = create_account()
    agent = Agents.default_agent!(other.id)
    assert json_response(post(conn, "/api/v2/agents/#{agent.id}/pause"), 404)
  end
end
