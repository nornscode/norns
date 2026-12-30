defmodule NornsWeb.TriggerControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account)
    conn = authenticated_conn(conn, account)
    %{conn: conn, account: account, subagent: subagent}
  end

  defp valid_params(subagent, attrs \\ %{}) do
    Map.merge(
      %{
        "subagent_id" => subagent.id,
        "name" => "trigger-#{System.unique_integer([:positive])}",
        "cron" => "0 9 * * 5",
        "message" => "post the weekly report"
      },
      attrs
    )
  end

  describe "POST /api/v2/triggers" do
    test "creates a trigger", %{conn: conn, subagent: subagent} do
      conn = post(conn, "/api/v2/triggers", valid_params(subagent, %{"name" => "friday-report"}))

      assert %{"data" => data} = json_response(conn, 201)
      assert data["name"] == "friday-report"
      assert data["cron"] == "0 9 * * 5"
      assert data["enabled"] == true
      assert data["subagent_id"] == subagent.id
      {:ok, next, 0} = DateTime.from_iso8601(data["next_fire_at"])
      assert DateTime.after?(next, DateTime.utc_now()) and Date.day_of_week(next) == 5
    end

    test "rejects an invalid cron expression", %{conn: conn, subagent: subagent} do
      conn = post(conn, "/api/v2/triggers", valid_params(subagent, %{"cron" => "whenever"}))
      assert %{"error" => %{"cron" => _}} = json_response(conn, 422)
    end

    test "rejects missing fields", %{conn: conn, subagent: subagent} do
      conn = post(conn, "/api/v2/triggers", %{"subagent_id" => subagent.id})
      assert %{"error" => _} = json_response(conn, 422)
    end

    test "rejects another tenant's agent", %{conn: conn} do
      other_subagent = create_subagent(create_account())

      conn = post(conn, "/api/v2/triggers", valid_params(other_subagent))
      assert %{"error" => %{"subagent_id" => _}} = json_response(conn, 422)
      assert Norns.Repo.aggregate(Norns.Triggers.Trigger, :count) == 0
    end
  end

  describe "GET /api/v2/triggers" do
    test "lists tenant triggers, optionally filtered by agent", %{conn: conn, account: account, subagent: subagent} do
      other_subagent = create_subagent(account)
      post(conn, "/api/v2/triggers", valid_params(subagent))
      post(conn, "/api/v2/triggers", valid_params(other_subagent))

      assert %{"data" => all} = json_response(get(conn, "/api/v2/triggers"), 200)
      assert length(all) == 2

      assert %{"data" => [only]} =
               json_response(get(conn, "/api/v2/triggers?subagent_id=#{subagent.id}"), 200)

      assert only["subagent_id"] == subagent.id
    end

    test "does not leak another tenant's triggers", %{conn: conn} do
      other_account = create_account()
      other_subagent = create_subagent(other_account)

      {:ok, other_trigger} =
        Norns.Triggers.create_trigger(%{
          account_id: other_account.id,
          subagent_id: other_subagent.id,
          name: "theirs",
          cron: "@daily",
          message: "hi"
        })

      assert %{"data" => []} = json_response(get(conn, "/api/v2/triggers"), 200)
      assert json_response(get(conn, "/api/v2/triggers/#{other_trigger.id}"), 404)
    end
  end

  describe "PATCH /api/v2/triggers/:id" do
    test "updates and can disable a trigger", %{conn: conn, subagent: subagent} do
      %{"data" => %{"id" => id}} =
        json_response(post(conn, "/api/v2/triggers", valid_params(subagent)), 201)

      conn = patch(conn, "/api/v2/triggers/#{id}", %{"enabled" => false, "cron" => "@hourly"})

      assert %{"data" => data} = json_response(conn, 200)
      assert data["enabled"] == false
      assert data["cron"] == "@hourly"
    end
  end

  describe "DELETE /api/v2/triggers/:id" do
    test "deletes a trigger", %{conn: conn, subagent: subagent} do
      %{"data" => %{"id" => id}} =
        json_response(post(conn, "/api/v2/triggers", valid_params(subagent)), 201)

      assert response(delete(conn, "/api/v2/triggers/#{id}"), 204)
      assert json_response(get(conn, "/api/v2/triggers/#{id}"), 404)
    end
  end

  describe "POST /api/v2/triggers/:id/fire" do
    test "starts a run immediately", %{conn: conn, subagent: subagent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      %{"data" => %{"id" => id}} =
        json_response(post(conn, "/api/v2/triggers", valid_params(subagent)), 201)

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      conn = post(conn, "/api/v2/triggers/#{id}/fire")

      assert %{"status" => "accepted", "run_id" => run_id} = json_response(conn, 202)

      receive do
        {:completed, _} -> :ok
      after
        5000 -> flunk("run did not complete")
      end

      run = Norns.Runs.get_run!(run_id)
      assert run.trigger_type == "schedule"
    end
  end
end
