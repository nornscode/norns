defmodule NornsWeb.EventControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.Triggers
  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    tenant = create_tenant()
    agent = create_agent(tenant)
    %{conn: authenticated_conn(conn, tenant), tenant: tenant, agent: agent}
  end

  defp await_run_completion(agent_id) do
    receive do
      {:completed, _} -> :ok
      {:error, _} -> :ok
    after
      5000 -> flunk("run did not finish (agent #{agent_id})")
    end
  end

  test "fires the subscribed triggers and says which", %{conn: conn, tenant: tenant, agent: agent} do
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

    {:ok, trigger} =
      Triggers.create_trigger(%{
        tenant_id: tenant.id,
        agent_id: agent.id,
        name: "zone-change",
        kind: "event",
        event: "location.zone_changed",
        message: "Now in {{to}}."
      })

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{agent.id}")

    conn =
      post(conn, "/api/v1/events", %{"event" => "location.zone_changed", "payload" => %{"to" => "America/Toronto"}})

    assert %{"status" => "accepted", "fired" => [%{"trigger_id" => id, "run_id" => run_id}], "skipped" => []} =
             json_response(conn, 202)

    assert id == trigger.id
    assert is_integer(run_id)
    await_run_completion(agent.id)
  end

  test "an event nobody listens for is accepted", %{conn: conn} do
    conn = post(conn, "/api/v1/events", %{"event" => "nobody.listens"})
    assert %{"fired" => [], "skipped" => []} = json_response(conn, 202)
  end

  test "rejects a malformed name or payload", %{conn: conn} do
    assert %{"error" => %{"event" => _}} = conn |> post("/api/v1/events", %{"event" => "Not OK"}) |> json_response(422)
    assert %{"error" => %{"event" => _}} = conn |> post("/api/v1/events", %{}) |> json_response(422)

    assert %{"error" => %{"payload" => _}} =
             conn |> post("/api/v1/events", %{"event" => "a.b", "payload" => "text"}) |> json_response(422)
  end

  test "needs a key", %{agent: _agent} do
    conn = post(build_conn(), "/api/v1/events", %{"event" => "a.b"})
    assert conn.status == 401
  end
end
