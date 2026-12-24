defmodule NornsWeb.RunLiveTest do
  use NornsWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ecto.Query, only: [from: 2]

  setup %{conn: conn} do
    account = create_account()
    conn = log_in(conn, account)
    subagent = create_subagent(account, %{name: "alpha"})

    {:ok, run} =
      Norns.Runs.create_run(%{
        subagent_id: subagent.id,
        account_id: account.id,
        trigger_type: "message",
        input: %{},
        status: "completed"
      })

    %{conn: conn, account: account, subagent: subagent, run: run}
  end

  defp llm_response(run, model, step) do
    {:ok, _} =
      Norns.Runs.append_event(run, %{
        event_type: "llm_response",
        source: "system",
        payload: %{"content" => "ok", "step" => step, "model" => model, "usage" => %{"input_tokens" => 10, "output_tokens" => 1}}
      })
  end

  test "shows the model the run used", %{conn: conn, run: run} do
    llm_response(run, "claude-opus-5-5", 1)
    llm_response(run, "claude-opus-5-5", 2)

    {:ok, view, _html} = live(conn, "/runs/#{run.id}")

    assert has_element?(view, "#run-model", "Model")
    assert has_element?(view, "#run-model", "claude-opus-5-5")
  end

  test "lists every model when a run used several", %{conn: conn, run: run} do
    llm_response(run, "claude-opus-5-5", 1)
    llm_response(run, "claude-haiku-5-5", 2)

    {:ok, view, _html} = live(conn, "/runs/#{run.id}")

    assert has_element?(view, "#run-model", "Models")
    assert has_element?(view, "#run-model", "claude-opus-5-5")
    assert has_element?(view, "#run-model", "claude-haiku-5-5")
  end

  test "a question shows the id an explicit reply names", %{conn: conn, run: run} do
    {:ok, _} =
      Norns.Runs.append_event(run, %{
        event_type: "waiting_for_user",
        source: "system",
        payload: %{"tool_call_id" => "call_q7", "question" => "Ship it?", "step" => 1}
      })

    {:ok, _view, html} = live(conn, "/runs/#{run.id}")
    assert html =~ "Question id"
    assert html =~ "call_q7"
  end

  test "a run with no LLM call yet says so", %{conn: conn, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")
    assert has_element?(view, "#run-model", "none yet")
  end

  test "from /runs, back goes to all runs and the agent is still linked", %{conn: conn, subagent: subagent, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")

    assert has_element?(view, ~s(#run-back[href="/runs"]))
    assert has_element?(view, ~s(#run-subagent[href="/subagents/#{subagent.id}"]), "alpha")
  end

  test "back to /runs keeps the list's filters", %{conn: conn, subagent: subagent, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}?subagent_id=#{subagent.id}&status=completed")

    assert has_element?(view, ~s(#run-back[href="/runs?subagent_id=#{subagent.id}&status=completed"]))
  end

  test "from an agent, back goes to that agent", %{conn: conn, subagent: subagent, run: run} do
    {:ok, view, _html} = live(conn, "/subagents/#{subagent.id}/runs/#{run.id}")

    assert has_element?(view, ~s(#run-back[href="/subagents/#{subagent.id}"]), "alpha")
    refute has_element?(view, "#run-agent")
  end

  test "a run under the wrong agent redirects to its own agent", %{conn: conn, account: account, subagent: subagent, run: run} do
    other = create_subagent(account, %{name: "beta"})
    path = "/subagents/#{subagent.id}/runs/#{run.id}"

    assert {:error, {:live_redirect, %{to: ^path}}} = live(conn, "/subagents/#{other.id}/runs/#{run.id}")
  end

  test "the agent page links runs under the agent", %{conn: conn, subagent: subagent, run: run} do
    {:ok, view, _html} = live(conn, "/subagents/#{subagent.id}")

    assert has_element?(view, ~s(a[href="/subagents/#{subagent.id}/runs/#{run.id}"]))
  end

  test "pages title the browser tab and link over the socket", %{conn: conn, subagent: subagent, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")
    assert page_title(view) == "Run ##{run.id} · alpha"
    assert has_element?(view, ~s(#run-back[data-phx-link="redirect"]))
    assert has_element?(view, ~s(#sidebar-nav a[href="/runs"][data-phx-link="redirect"]))

    {:ok, view, _html} = live(conn, "/subagents/#{subagent.id}")
    assert page_title(view) == "alpha"

    {:ok, view, _html} = live(conn, "/runs")
    assert page_title(view) == "Runs"

    {:ok, view, _html} = live(conn, "/costs/#{subagent.id}")
    assert page_title(view) == "Costs · alpha"
  end

  test "the run page tells the story of the request across agents", %{conn: conn, account: account, subagent: subagent, run: run} do
    helper = create_subagent(account, %{name: "helper", agent_id: subagent.agent_id})

    {:ok, child} =
      Norns.Runs.create_run(%{
        subagent_id: helper.id,
        account_id: account.id,
        trigger_type: "message",
        status: "running",
        input: %{"user_message" => "remind Anson about the dentist"},
        origin_run_id: run.id,
        origin: %{"kind" => "run", "run_id" => run.id}
      })

    later = DateTime.add(run.inserted_at, 3 * 86_400, :second)
    Norns.Repo.update_all(from(r in Norns.Runs.Run, where: r.id == ^child.id), set: [inserted_at: later])

    {:ok, view, _html} = live(conn, "/subagents/#{helper.id}/runs/#{child.id}")

    assert has_element?(view, "#run-story", "2 runs across 2 subagents")
    assert has_element?(view, ~s(#run-story li[data-story-run="#{run.id}"] a[href="/subagents/#{subagent.id}/runs/#{run.id}"]), "alpha")
    assert has_element?(view, ~s(#run-story li[data-story-run="#{child.id}"]), "started by a tool")
    assert has_element?(view, ~s(#run-story li[data-story-run="#{child.id}"]), "remind Anson")
    assert has_element?(view, "#run-story", "3 days later")

    # A run joining the request shows up live.
    {:ok, third} =
      Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", status: "running", origin_run_id: child.id, origin: %{"kind" => "run", "run_id" => child.id}})

    Norns.Runs.broadcast_activity(third, :agent_started)
    send(view.pid, :reload_story)
    assert has_element?(view, ~s(#run-story li[data-story-run="#{third.id}"]))
  end

  test "a run alone has no story section", %{conn: conn, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")
    refute has_element?(view, "#run-story")
  end

  test "shows outcomes and records one from the page", %{conn: conn, run: run} do
    {:ok, _} = Norns.Runs.Outcomes.record(run, %{"label" => "performed", "score" => 3, "text" => "120 likes", "by" => %{"kind" => "api", "key" => "goodhype"}})

    {:ok, view, _html} = live(conn, "/runs/#{run.id}")
    assert has_element?(view, "#run-outcomes", "performed")
    assert has_element?(view, "#run-outcomes", "120 likes")
    assert has_element?(view, "#run-outcomes", "API (goodhype)")

    view |> element("#outcome-form") |> render_submit(%{"label" => "bad", "score" => "", "text" => "wrong tone"})
    assert has_element?(view, "#run-outcomes", "wrong tone")
    assert [%{payload: %{"label" => "performed"}}, %{payload: %{"label" => "bad", "by" => %{"kind" => "dashboard"}}}] = Norns.Runs.Outcomes.list(run.id)
  end

  test "an outcome recorded elsewhere appears on an open page", %{conn: conn, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")
    refute has_element?(view, "#run-outcomes", "good")

    {:ok, _} = Norns.Runs.Outcomes.record(run, %{"label" => "good"})
    assert render(view) =~ "good"
    assert has_element?(view, "#run-outcomes [id^=outcome-]", "good")
  end
end
