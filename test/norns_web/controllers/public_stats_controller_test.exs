defmodule NornsWeb.PublicStatsControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.PublicStats

  setup do
    previous = Application.get_env(:norns, :public_stats)
    PublicStats.reset_cache()

    on_exit(fn ->
      PublicStats.reset_cache()
      if previous, do: Application.put_env(:norns, :public_stats, previous), else: Application.delete_env(:norns, :public_stats)
    end)

    :ok
  end

  defp enable(opts \\ []) do
    Application.put_env(:norns, :public_stats, Keyword.merge([enabled: true, origins: ["*"]], opts))
  end

  test "404 when the operator has not turned it on", %{conn: conn} do
    Application.put_env(:norns, :public_stats, enabled: false)
    assert conn |> get("/api/v1/public/stats") |> json_response(404)
  end

  test "counts agents and runs across tenants, without auth", %{conn: conn} do
    enable()
    t1 = create_tenant()
    t2 = create_tenant()
    a1 = create_agent(t1)
    create_agent(t2)
    {:ok, _} = Norns.Runs.create_run(%{agent_id: a1.id, tenant_id: t1.id, trigger_type: "message", input: %{}})

    conn = get(conn, "/api/v1/public/stats")
    body = json_response(conn, 200)

    assert body == %{"agents" => 2, "runs" => 1, "runs_24h" => 1}
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
  end

  test "leaves out archived agents", %{conn: conn} do
    enable()
    t = create_tenant()
    create_agent(t)
    create_agent(t, %{archived_at: DateTime.utc_now()})

    assert %{"agents" => 1} = conn |> get("/api/v1/public/stats") |> json_response(200)
  end

  test "echoes only allowlisted origins", %{conn: conn} do
    enable(origins: ["https://deeptree.com"])

    ok = conn |> put_req_header("origin", "https://deeptree.com") |> get("/api/v1/public/stats")
    assert get_resp_header(ok, "access-control-allow-origin") == ["https://deeptree.com"]

    other = build_conn() |> put_req_header("origin", "https://evil.example") |> get("/api/v1/public/stats")
    assert get_resp_header(other, "access-control-allow-origin") == []
  end
end
