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
    assert has_element?(view, "#tool-ping")
  end

  test "says so when no worker has registered tools", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/tools")
    assert html =~ "No worker has registered tools yet."
    assert html =~ "launch_agent"
  end
end
