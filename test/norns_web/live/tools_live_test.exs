defmodule NornsWeb.ToolsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.Tools.WorkerTools

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, account: account}
  end

  defp tool_def(name, extra \\ %{}), do: Map.merge(%{"name" => name, "description" => "does #{name}", "input_schema" => %{}}, extra)

  test "lists packs, each linking to its tools", %{conn: conn, account: account} do
    :ok = WorkerTools.record(account.id, "bubbo", [tool_def("provision_environment", %{"pack" => "coding"}), tool_def("ping")])
    create_subagent(account, %{name: "coder", model_config: %{"tools" => %{"mode" => "allowlist", "packs" => ["coding"]}}})

    {:ok, view, _html} = live(conn, "/tools")

    assert has_element?(view, "#pack-coding", "bubbo")
    assert has_element?(view, "#pack-coding", "coder")
    assert has_element?(view, "#pack-coding a[href='/tools/packs/coding']")
    assert has_element?(view, "#pack-none a[href='/tools/packs/_none']")
    refute has_element?(view, "#tool-provision_environment")
  end

  test "a pack's page lists its tools", %{conn: conn, account: account} do
    :ok = WorkerTools.record(account.id, "bubbo", [tool_def("provision_environment", %{"pack" => "coding"}), tool_def("ping")])

    {:ok, view, _html} = live(conn, "/tools/packs/coding")
    assert has_element?(view, "#tool-provision_environment", "does provision_environment")
    assert has_element?(view, "#tool-provision_environment", "gone")
    refute has_element?(view, "#tool-ping")

    {:ok, view, _html} = live(conn, "/tools/packs/_none")
    assert has_element?(view, "#tool-ping a[href='/tools/ping']")
  end

  test "a tool's page shows its workers, definitions, health and calls", %{conn: conn, account: account} do
    schema = %{"type" => "object", "properties" => %{"repo" => %{"type" => "string"}}}
    :ok = WorkerTools.record(account.id, "bubbo", [tool_def("provision_environment", %{"pack" => "coding", "input_schema" => schema})])
    :ok = WorkerTools.record(account.id, "bubbo-2", [tool_def("provision_environment", %{"pack" => "coding", "description" => "older"})])
    subagent = create_subagent(account, %{name: "coder"})

    {:ok, _} =
      Norns.Tools.Health.record(%{account_id: account.id, subagent_id: subagent.id, name: "provision_environment", status: "ok", duration_ms: 12, content: "done"})

    {:ok, view, _html} = live(conn, "/tools/provision_environment")

    assert has_element?(view, "#conflict")
    assert has_element?(view, "#definition-0", "bubbo")
    assert has_element?(view, "#definition-1", "older")
    assert has_element?(view, "#definition-0", "repo")
    assert has_element?(view, "#tool-health", "100.0%")
    assert has_element?(view, "#recent-calls", "coder")
    assert has_element?(view, "#offered-to", "coder")
    assert has_element?(view, "a[href='/tools/packs/coding']")
  end

  test "a tool no worker serves says so", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/tools/nope")
    assert html =~ "No worker serves a tool called"
  end

  test "says so when no worker has registered tools", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/tools")
    assert html =~ "No worker has registered tools yet."
    assert html =~ "launch_agent"
  end
end
