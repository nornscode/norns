defmodule NornsWeb.RunsLiveTest do
  use NornsWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, account: account}
  end

  defp create_run(account, subagent, attrs \\ %{}) do
    {:ok, run} =
      Norns.Runs.create_run(
        Map.merge(
          %{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "completed"},
          attrs
        )
      )

    run
  end

  test "asks for a token when not authenticated" do
    {:ok, _view, html} = live(Phoenix.ConnTest.build_conn(), "/runs")
    assert html =~ "Not authenticated"
  end

  test "lists runs across agents", %{conn: conn, account: account} do
    alpha = create_subagent(account, %{name: "alpha"})
    beta = create_subagent(account, %{name: "beta"})
    a = create_run(account, alpha, %{input: %{"user_message" => "hello alpha"}})
    b = create_run(account, beta)

    {:ok, view, _html} = live(conn, "/runs")

    assert has_element?(view, "#run-#{a.id}", "alpha")
    assert has_element?(view, "#run-#{a.id}", "hello alpha")
    assert has_element?(view, "#run-#{b.id}", "beta")
  end

  test "shows the models each run used", %{conn: conn, account: account} do
    alpha = create_subagent(account, %{name: "alpha"})
    used = create_run(account, alpha)
    idle = create_run(account, alpha)

    for {model, step} <- [{"claude-opus-5-5", 1}, {"claude-haiku-5-5", 2}, {"claude-opus-5-5", 3}] do
      {:ok, _} =
        Norns.Runs.append_event(used, %{
          event_type: "llm_response",
          source: "system",
          payload: %{"content" => "ok", "step" => step, "model" => model, "usage" => %{}}
        })
    end

    {:ok, view, _html} = live(conn, "/runs")

    assert has_element?(view, "#run-#{used.id}-models", "claude-opus-5-5, claude-haiku-5-5")
    refute has_element?(view, "#run-#{idle.id}-models")
  end

  test "does not show another tenant's runs", %{conn: conn} do
    other = create_account()
    run = create_run(other, create_subagent(other))

    {:ok, view, _html} = live(conn, "/runs")
    refute has_element?(view, "#run-#{run.id}")
  end

  test "filters by agent and status from the query string", %{conn: conn, account: account} do
    alpha = create_subagent(account, %{name: "alpha"})
    beta = create_subagent(account, %{name: "beta"})
    done = create_run(account, alpha)
    failed = create_run(account, alpha, %{status: "failed"})
    other = create_run(account, beta)

    {:ok, view, _html} = live(conn, "/runs?subagent_id=#{alpha.id}")
    assert has_element?(view, "#run-#{done.id}")
    assert has_element?(view, "#run-#{failed.id}")
    refute has_element?(view, "#run-#{other.id}")

    {:ok, view, _html} = live(conn, "/runs?subagent_id=#{alpha.id}&status=failed")
    refute has_element?(view, "#run-#{done.id}")
    assert has_element?(view, "#run-#{failed.id}")
  end

  test "changing the filter patches the URL", %{conn: conn, account: account} do
    alpha = create_subagent(account, %{name: "alpha"})
    beta = create_subagent(account, %{name: "beta"})
    a = create_run(account, alpha)
    b = create_run(account, beta)

    {:ok, view, _html} = live(conn, "/runs")

    view
    |> form("#runs-filter", %{"subagent_id" => to_string(beta.id), "status" => ""})
    |> render_change()

    assert_patch(view, "/runs?subagent_id=#{beta.id}")
    refute has_element?(view, "#run-#{a.id}")
    assert has_element?(view, "#run-#{b.id}")
  end

  test "run links carry the filters so the run page can link back to them", %{conn: conn, account: account} do
    alpha = create_subagent(account, %{name: "alpha"})
    failed = create_run(account, alpha, %{status: "failed"})

    {:ok, view, _html} = live(conn, "/runs?subagent_id=#{alpha.id}&status=failed")
    assert has_element?(view, ~s(#run-#{failed.id}[href="/runs/#{failed.id}?subagent_id=#{alpha.id}&status=failed"]))

    {:ok, view, _html} = live(conn, "/runs")
    assert has_element?(view, ~s(#run-#{failed.id}[href="/runs/#{failed.id}"]))
  end

  test "ignores a malformed filter", %{conn: conn, account: account} do
    run = create_run(account, create_subagent(account))

    {:ok, view, _html} = live(conn, "/runs?subagent_id=nope&status=bogus")
    assert has_element?(view, "#run-#{run.id}")
  end

  test "shows each run's outcome and filters by it", %{conn: conn, account: account} do
    subagent = create_subagent(account, %{name: "poster"})
    good = create_run(account, subagent)
    plain = create_run(account, subagent)
    {:ok, _} = Norns.Runs.Outcomes.record(good, %{"label" => "good"})

    {:ok, view, _html} = live(conn, "/runs")
    assert has_element?(view, "#run-#{good.id}-outcome", "good")
    refute has_element?(view, "#run-#{plain.id}-outcome")

    view |> element("#runs-filter") |> render_change(%{"outcome" => "good"})
    assert_patch(view, "/runs?outcome=good")
    assert has_element?(view, "#run-#{good.id}")
    refute has_element?(view, "#run-#{plain.id}")

    {:ok, view, _html} = live(conn, "/runs?outcome=none")
    assert has_element?(view, "#run-#{plain.id}")
    refute has_element?(view, "#run-#{good.id}")
  end
end
