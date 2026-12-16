defmodule Norns.Runs.OutcomesTest do
  use Norns.DataCase, async: true

  alias Norns.{History, Runs}
  alias Norns.Runs.Outcomes
  alias Norns.Connections
  alias Norns.Connections.{Feedback, Outbound}

  setup do
    account = create_account()
    subagent = create_subagent(account, %{name: "poster"})
    %{account: account, subagent: subagent, scope: [subagent.agent_id]}
  end

  defp run(account, subagent, attrs \\ %{}) do
    {:ok, run} =
      Runs.create_run(Map.merge(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "message", status: "completed"}, attrs))

    run
  end

  describe "record/2" do
    test "appends an outcome event after the run's own log", %{account: account, subagent: subagent} do
      r = run(account, subagent)
      {:ok, _} = Runs.append_event(r, %{event_type: "run_completed", payload: %{"output" => "done"}})

      assert {:ok, event} = Outcomes.record(r, %{"label" => "performed", "score" => 0.8, "text" => "120 likes"})
      assert event.event_type == "outcome"
      assert event.sequence == 2
      assert event.payload["label"] == "performed"
      assert event.payload["score"] == 0.8
      assert event.payload["by"] == %{"kind" => "api"}

      assert [%{payload: %{"label" => "performed"}}] = Outcomes.list(r.id)
    end

    test "validates label, score and text", %{account: account, subagent: subagent} do
      r = run(account, subagent)
      assert {:error, "label is required"} = Outcomes.record(r, %{"label" => " "})
      assert {:error, "label is required"} = Outcomes.record(r, %{})
      assert {:error, "score must be a number"} = Outcomes.record(r, %{"label" => "good", "score" => "high"})
      assert {:error, "text must be a string"} = Outcomes.record(r, %{"label" => "good", "text" => 4})
      assert {:ok, %{payload: %{"score" => 3}}} = Outcomes.record(r, %{"label" => "good", "score" => "3"})
    end

    test "a repeated key is not recorded twice", %{account: account, subagent: subagent} do
      r = run(account, subagent)
      {:ok, first} = Outcomes.record(r, %{"label" => "good", "key" => "post-1"})
      {:ok, again} = Outcomes.record(r, %{"label" => "bad", "key" => "post-1"})
      assert again.id == first.id
      assert length(Outcomes.list(r.id)) == 1
    end

    test "does not become the failure inspector's last event", %{account: account, subagent: subagent} do
      r = run(account, subagent, %{status: "failed"})
      {:ok, _} = Runs.append_event(r, %{event_type: "run_started", payload: %{}})
      {:ok, _} = Outcomes.record(r, %{"label" => "bad"})
      assert %{"last_event" => %{"event_type" => "run_started"}} = Runs.failure_inspector(r)
    end
  end

  describe "filtering runs" do
    test "by the newest outcome's label, any, or none", %{account: account, subagent: subagent} do
      good = run(account, subagent)
      flipped = run(account, subagent)
      plain = run(account, subagent)

      {:ok, _} = Outcomes.record(good, %{"label" => "good"})
      {:ok, _} = Outcomes.record(flipped, %{"label" => "good"})
      {:ok, _} = Outcomes.record(flipped, %{"label" => "bad"})

      ids = fn opts -> account.id |> Runs.list_runs_for_account(opts) |> Enum.map(& &1.id) |> Enum.sort() end

      assert ids.(outcome: "good") == [good.id]
      assert ids.(outcome: "bad") == [flipped.id]
      assert ids.(outcome: :any) == Enum.sort([good.id, flipped.id])
      assert ids.(outcome: :none) == [plain.id]

      latest = Outcomes.latest_by_run([good.id, flipped.id, plain.id])
      assert latest[good.id]["label"] == "good"
      assert latest[flipped.id]["label"] == "bad"
      refute Map.has_key?(latest, plain.id)

      assert Enum.sort(Outcomes.labels(account.id)) == ["bad", "good"]
    end
  end

  describe "history" do
    test "search finds outcomes and every hit carries its run's outcome", %{account: account, subagent: subagent, scope: scope} do
      r = run(account, subagent)
      {:ok, _} = Runs.append_event(r, %{event_type: "llm_response", payload: %{"content" => "Post about durable agents", "step" => 1}})
      {:ok, _} = Outcomes.record(r, %{"label" => "performed", "score" => 5, "text" => "Most replies this month"})

      {:ok, %{"hits" => hits}} = History.search(account.id, %{"query" => "replies month"}, scope)
      assert [%{"event_type" => "outcome", "run_id" => run_id}] = hits
      assert run_id == r.id

      {:ok, %{"hits" => [hit]}} = History.search(account.id, %{"query" => "durable agents"}, scope)
      assert hit["event_type"] == "llm_response"
      assert hit["outcome"] == %{"label" => "performed", "score" => 5}
    end

    test "query ranks runs by outcome score and filters and groups by outcome", %{account: account, subagent: subagent, scope: scope} do
      best = run(account, subagent, %{input: %{"user_message" => "post A"}})
      worst = run(account, subagent, %{input: %{"user_message" => "post B"}})
      middle = run(account, subagent, %{input: %{"user_message" => "post C"}})
      _none = run(account, subagent, %{input: %{"user_message" => "post D"}})

      {:ok, _} = Outcomes.record(best, %{"label" => "performed", "score" => 9})
      {:ok, _} = Outcomes.record(worst, %{"label" => "flopped", "score" => -2})
      {:ok, _} = Outcomes.record(middle, %{"label" => "performed", "score" => 3})

      {:ok, %{"rows" => rows}} = History.Query.run(account.id, %{"from" => "runs", "order" => "best", "limit" => 3}, scope)
      assert Enum.map(rows, & &1["run_id"]) == [best.id, middle.id, worst.id]
      assert hd(rows)["outcome"] == "performed"
      assert hd(rows)["score"] == 9.0

      {:ok, %{"rows" => [row | _]}} = History.Query.run(account.id, %{"from" => "runs", "order" => "worst"}, scope)
      assert row["run_id"] == worst.id

      {:ok, %{"rows" => rows}} = History.Query.run(account.id, %{"from" => "runs", "where" => %{"outcome" => "none"}}, scope)
      assert length(rows) == 1

      {:ok, %{"rows" => groups}} = History.Query.run(account.id, %{"from" => "runs", "group_by" => ["outcome"]}, scope)
      assert Enum.find(groups, &(&1["outcome"] == "performed"))["count"] == 2

      {:ok, %{"rows" => [event_row]}} =
        History.Query.run(account.id, %{"from" => "events", "where" => %{"outcome" => "flopped"}}, scope)

      assert event_row["run_id"] == worst.id
      assert event_row["score"] == -2

      assert {:error, "invalid_order"} = History.Query.run(account.id, %{"from" => "events", "order" => "best"}, scope)
    end

    test "describe lists outcome labels", %{account: account, subagent: subagent, scope: scope} do
      {:ok, _} = Outcomes.record(run(account, subagent), %{"label" => "good"})
      {:ok, described} = History.describe(account.id, scope)
      assert described["outcome_labels"] == ["good"]
    end
  end

  describe "feedback from a connection" do
    setup %{account: account, subagent: subagent} do
      {:ok, slack} =
        Connections.create_connection(%{"account_id" => account.id, "name" => "team-slack", "connector" => "slack"}, %{"bot_token" => "x"})

      r = run(account, subagent, %{trigger_type: "channel"})

      {:ok, out} =
        Connections.record_message(%{
          account_id: account.id,
          connection_id: slack.id,
          direction: "out",
          status: "pending",
          text: "Here's a draft",
          run_id: r.id
        })

      {:ok, _} = Outbound.delivered(slack.id, out.id, true, nil, "1700000000.000200")
      %{slack: slack, run: r}
    end

    test "a thumbs-down becomes a negative outcome on the run that sent the message", %{slack: slack, run: r} do
      feedback = %{"message" => "1700000000.000200", "kind" => "reaction", "reaction" => "-1", "sender" => %{"id" => "U1", "name" => "Anson"}}

      assert {:ok, event} = Feedback.record(slack, feedback)
      assert event.run_id == r.id
      assert %{"label" => "negative", "score" => -1, "by" => %{"kind" => "connection", "connection" => "team-slack", "sender" => %{"name" => "Anson"}}} = event.payload

      # A redelivery is not recorded again.
      assert {:ok, again} = Feedback.record(slack, feedback)
      assert again.id == event.id
      assert length(Outcomes.list(r.id)) == 1
    end

    test "reactions and edits map to labels", %{slack: slack, run: r} do
      {:ok, %{payload: %{"label" => "positive", "score" => 1}}} =
        Feedback.record(slack, %{"message" => "1700000000.000200", "kind" => "reaction", "reaction" => "+1::skin-tone-3"})

      {:ok, %{payload: %{"label" => "reaction", "text" => "eyes"}}} =
        Feedback.record(slack, %{"message" => "1700000000.000200", "kind" => "reaction", "reaction" => "eyes"})

      {:ok, %{payload: %{"label" => "edited", "text" => "Here's the final"}}} =
        Feedback.record(slack, %{"message" => "1700000000.000200", "kind" => "edit", "text" => "Here's the final"})

      assert length(Outcomes.list(r.id)) == 3
    end

    test "feedback on a message the agent didn't send is not found", %{slack: slack} do
      assert {:error, :not_found} = Feedback.record(slack, %{"message" => "nope", "kind" => "reaction", "reaction" => "+1"})
      assert {:error, :invalid} = Feedback.record(slack, %{"message" => "1700000000.000200", "kind" => "poke"})
    end
  end
end
