defmodule NornsWeb.WorkersLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.Workers.WorkerRegistry

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, account: account}
  end

  defp register_worker(account, worker_id, opts \\ []) do
    WorkerRegistry.register_worker(
      account.id,
      worker_id,
      self(),
      Keyword.get(opts, :tools, []),
      capabilities: Keyword.get(opts, :capabilities, [:tools]),
      gard: Keyword.get(opts, :gard)
    )

    on_exit(fn -> WorkerRegistry.unregister_worker(account.id, worker_id) end)
  end

  defp tool_def(name) do
    %{"name" => name, "description" => "does #{name}", "input_schema" => %{"type" => "object"}}
  end

  test "asks for a token when not authenticated" do
    {:ok, _view, html} = live(Phoenix.ConnTest.build_conn(), "/workers")
    assert html =~ "Not authenticated"
  end

  test "says so when no worker is connected", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/workers")
    assert html =~ "No workers connected"
  end

  test "lists connected workers with capabilities, tools, and gard", %{
    conn: conn,
    account: account
  } do
    register_worker(account, "slack-connector",
      tools: [tool_def("post_to_slack"), tool_def("list_slack_channels")],
      capabilities: [:llm, :tools]
    )

    register_worker(account, "coding-worker", gard: "gard_abc")

    {:ok, _view, html} = live(conn, "/workers")

    assert html =~ "slack-connector"
    assert html =~ "2 tools"
    assert html =~ "no pack"
    assert html =~ "llm"
    assert html =~ "coding-worker"
    assert html =~ "gard gard_abc"
    assert html =~ "no tools"
  end

  test "groups a worker's tools by pack and opens a pack to list its tools", %{
    conn: conn,
    account: account
  } do
    register_worker(account, "tools-worker",
      tools: [
        Map.put(tool_def("gmail_search"), "pack", "google"),
        Map.put(tool_def("calendar_list"), "pack", "google"),
        Map.put(tool_def("github_pr"), "pack", "github"),
        tool_def("now")
      ]
    )

    {:ok, view, html} = live(conn, "/workers")

    assert html =~ "4 tools"
    assert html =~ "in 2 packs"
    assert has_element?(view, "#pack-tools-worker-google", "google")
    assert has_element?(view, "#pack-tools-worker-_none", "no pack")
    refute html =~ "gmail_search"

    html = view |> element("#pack-tools-worker-google") |> render_click()
    assert html =~ "calendar_list"
    assert html =~ ~s(href="/tools/gmail_search")
    refute html =~ "github_pr"

    html = view |> element("#pack-tools-worker-google") |> render_click()
    refute html =~ "gmail_search"
  end

  test "shows a draining worker as draining", %{conn: conn, account: account} do
    register_worker(account, "shutting-down")
    WorkerRegistry.drain_worker(account.id, "shutting-down")

    {:ok, _view, html} = live(conn, "/workers")
    assert html =~ "draining"
  end

  test "refresh picks up a worker that connected after mount", %{conn: conn, account: account} do
    {:ok, view, html} = live(conn, "/workers")
    refute html =~ "late-worker"

    register_worker(account, "late-worker")
    assert render_click(view, "refresh") =~ "late-worker"
  end

  describe "serverless workers" do
    defp declare(account, worker_id, opts) do
      worker = %Norns.Workers.ServerlessWorker{
        account_id: account.id,
        worker_id: worker_id,
        wake_url: "http://worker.test/wake",
        secret: "s",
        tools: Keyword.get(opts, :tools, []),
        capabilities: Keyword.get(opts, :capabilities, ["tools"]),
        enabled: true
      }

      :ok = WorkerRegistry.register_serverless_worker(worker)
      on_exit(fn -> WorkerRegistry.unregister_serverless_worker(account.id, worker_id) end)
    end

    test "a declared worker with no connection is listed as asleep", %{
      conn: conn,
      account: account
    } do
      declare(account, "search-fn",
        tools: [tool_def("web_search")],
        capabilities: ["llm", "tools"]
      )

      {:ok, _view, html} = live(conn, "/workers")

      assert html =~ "Asleep"
      assert html =~ "search-fn"
      assert html =~ "never woken"
      assert html =~ "1 tool"
      assert html =~ "no pack"
      # Nothing is connected, so the connected list is still empty.
      assert html =~ "No workers connected"
    end

    test "an awake serverless worker is listed once, as connected", %{
      conn: conn,
      account: account
    } do
      declare(account, "search-fn", tools: [tool_def("web_search")])
      register_worker(account, "search-fn", tools: [tool_def("web_search")])

      {:ok, _view, html} = live(conn, "/workers")

      refute html =~ "Asleep"
      assert html =~ "serverless"
      assert html =~ ~s(id="worker-search-fn")
      refute html =~ ~s(id="asleep-search-fn")
    end
  end

  test "does not list another tenant's workers", %{conn: conn} do
    other = create_account()
    register_worker(other, "other-worker")

    {:ok, _view, html} = live(conn, "/workers")
    refute html =~ "other-worker"
  end
end
