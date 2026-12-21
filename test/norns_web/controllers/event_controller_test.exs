defmodule NornsWeb.EventControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.Triggers
  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account)
    %{conn: authenticated_conn(conn, account), account: account, subagent: subagent}
  end

  defp await_run_completion(subagent_id) do
    receive do
      {:completed, _} -> :ok
      {:error, _} -> :ok
    after
      5000 -> flunk("run did not finish (agent #{subagent_id})")
    end
  end

  test "fires the subscribed triggers and says which", %{conn: conn, account: account, subagent: subagent} do
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

    {:ok, trigger} =
      Triggers.create_trigger(%{
        account_id: account.id,
        subagent_id: subagent.id,
        name: "zone-change",
        kind: "event",
        event: "location.zone_changed",
        message: "Now in {{to}}."
      })

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    conn =
      post(conn, "/api/v2/events", %{"event" => "location.zone_changed", "payload" => %{"to" => "America/Toronto"}})

    assert %{"status" => "accepted", "fired" => [%{"trigger_id" => id, "run_id" => run_id}], "skipped" => []} =
             json_response(conn, 202)

    assert id == trigger.id
    assert is_integer(run_id)
    await_run_completion(subagent.id)
  end

  test "an event nobody listens for is accepted", %{conn: conn} do
    conn = post(conn, "/api/v2/events", %{"event" => "nobody.listens"})
    assert %{"fired" => [], "skipped" => []} = json_response(conn, 202)
  end

  test "rejects a malformed name or payload", %{conn: conn} do
    assert %{"error" => %{"event" => _}} = conn |> post("/api/v2/events", %{"event" => "Not OK"}) |> json_response(422)
    assert %{"error" => %{"event" => _}} = conn |> post("/api/v2/events", %{}) |> json_response(422)

    assert %{"error" => %{"payload" => _}} =
             conn |> post("/api/v2/events", %{"event" => "a.b", "payload" => "text"}) |> json_response(422)
  end

  test "needs a key", %{subagent: _subagent} do
    conn = post(build_conn(), "/api/v2/events", %{"event" => "a.b"})
    assert conn.status == 401
  end

  test "lists the latest events with their deliveries", %{conn: conn, account: account, subagent: subagent} do
    {:ok, trigger} =
      Triggers.create_trigger(%{account_id: account.id, subagent_id: subagent.id, name: "deploys", kind: "event", event: "deploy.done", message: "Deployed."})

    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, %{event_id: id}} = Triggers.fire_event(account.id, "deploy.done", %{"sha" => "abc"})
    await_run_completion(subagent.id)
    {:ok, _} = Triggers.fire_event(account.id, "nobody.listens", %{})

    assert %{"data" => [%{"event" => "nobody.listens", "deliveries" => []}, %{"id" => ^id, "event" => "deploy.done", "source" => "api", "payload" => %{"sha" => "abc"}, "deliveries" => [d]}]} =
             conn |> get("/api/v2/events") |> json_response(200)

    assert d["trigger_id"] == trigger.id and d["status"] == "delivered" and d["run_id"]
    assert %{"data" => [%{"event" => "deploy.done"}]} = conn |> get("/api/v2/events?event=deploy.done") |> json_response(200)
  end
end
