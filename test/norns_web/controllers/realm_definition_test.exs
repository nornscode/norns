defmodule NornsWeb.RealmDefinitionTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.{Agents, Realms, Runs}

  setup %{conn: conn} do
    tenant = create_tenant()
    %{conn: authenticated_conn(conn, tenant), tenant: tenant}
  end

  defp sub(name, extra \\ %{}), do: Map.merge(%{"name" => name, "system_prompt" => "You are #{name}."}, extra)

  defp put_def(conn, realm, body), do: conn |> put("/api/v1/realms/#{realm}/definition", body) |> json_response(200)

  test "the first push creates the realm, its agents and version 1", %{conn: conn, tenant: tenant} do
    body = %{
      "name" => "Fulla",
      "subagents" => [sub("fulla"), sub("fulla-reminder"), sub("fulla-group-a", %{"family" => "fulla-group"})],
      "channels" => [%{"name" => "signal", "to" => ["fulla", "fulla-group-a"]}]
    }

    %{"data" => data} = put_def(conn, "fulla", body)

    assert %{"version" => 1, "changed" => true, "realm" => %{"slug" => "fulla", "name" => "Fulla"}} = data
    assert data["agents"] |> Enum.map(& &1["name"]) == ["fulla", "fulla-group-a", "fulla-reminder"]
    assert Enum.all?(data["agents"], &(&1["definition_version"] == 1))

    realm = Realms.get_realm_by_slug(tenant.id, "fulla")
    assert %{family: "fulla-group"} = Agents.get_agent_by_name(tenant.id, "fulla-group-a")
    assert [%{"name" => "signal", "to" => ["fulla", "fulla-group-a"]}] = Realms.Definition.channels(realm.id)

    # The same push again changes nothing and makes no version.
    assert %{"data" => %{"version" => 1, "changed" => false}} = put_def(conn, "fulla", body)
  end

  test "a push that leaves out role and purpose keeps the ones set on the dashboard", %{conn: conn, tenant: tenant} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder")]})
    reminder = Agents.get_agent_by_name(tenant.id, "fulla-reminder")
    {:ok, _} = Agents.update_agent(reminder, %{role: "entry_point", purpose: "Reminds."})

    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder", %{"system_prompt" => "Remind."})]})

    assert %{role: "entry_point", purpose: "Reminds.", system_prompt: "Remind."} = Agents.get_agent_by_name(tenant.id, "fulla-reminder")
  end

  test "a change is the next version with a diff; a dropped agent is archived", %{conn: conn, tenant: tenant} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder"), sub("fulla-watch")]})
    loose = create_agent(tenant, %{name: "made-by-hand", realm_id: Realms.get_realm_by_slug(tenant.id, "fulla").id})

    %{"data" => data} =
      put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder", %{"system_prompt" => "Remind."}), sub("fulla-meeting")]})

    assert data["version"] == 2

    assert data["diff"] == %{
             "added" => ["fulla-meeting"],
             "removed" => ["fulla-watch"],
             "changed" => %{"fulla-reminder" => ["system_prompt"]},
             "channels_added" => [],
             "channels_removed" => []
           }

    assert data["summary"] == "fulla-reminder: system_prompt; added fulla-meeting; removed fulla-watch"

    refute Agents.get_agent_by_name(tenant.id, "fulla-watch")
    # Never declared, never touched.
    assert Agents.get_agent_by_name(tenant.id, loose.name)

    # Runs record the version their agent was on.
    reminder = Agents.get_agent_by_name(tenant.id, "fulla-reminder")
    {:ok, run} = Runs.create_run(%{tenant_id: tenant.id, agent_id: reminder.id, trigger_type: "message"})
    assert run.definition_version == 2

    assert %{"data" => [%{"number" => 2}, %{"number" => 1, "summary" => "added fulla, fulla-reminder, fulla-watch" <> _}]} =
             conn |> get("/api/v1/realms/fulla/versions") |> json_response(200)

    assert %{"data" => %{"number" => 2, "definition" => %{"subagents" => [_, _, _]}}} =
             conn |> get("/api/v1/realms/fulla/definition") |> json_response(200)
  end

  test "rejects bad definitions and writes nothing", %{conn: conn, tenant: tenant} do
    assert %{"error" => %{"subagents" => _}} =
             conn |> put("/api/v1/realms/fulla/definition", %{"subagents" => [%{"name" => "x"}]}) |> json_response(422)

    assert %{"error" => %{"channels" => _}} =
             conn
             |> put("/api/v1/realms/fulla/definition", %{"subagents" => [sub("a")], "channels" => [%{"name" => "web", "to" => ["b"]}]})
             |> json_response(422)

    create_agent(tenant, %{name: "taken"})

    assert %{"error" => %{"subagents" => ["already used in another realm: taken"]}} =
             conn |> put("/api/v1/realms/fulla/definition", %{"subagents" => [sub("taken")]}) |> json_response(422)

    refute Agents.get_agent_by_name(tenant.id, "a")
    assert Realms.Definition.latest(Realms.get_realm_by_slug(tenant.id, "fulla").id) == nil
  end

  test "a key limited to other realms can't push or create a realm", %{conn: conn, tenant: tenant} do
    {:ok, other} = Realms.create_realm(tenant.id, %{"name" => "Other"})
    {:ok, key} = Norns.Tenants.create_api_key(tenant.id, %{name: "narrow", scope: %{"kind" => "api", "realms" => [other.id]}})
    conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer #{key.token}")

    assert conn |> put("/api/v1/realms/fulla/definition", %{"subagents" => [sub("a")]}) |> json_response(404)
    assert %{"data" => %{"version" => 1}} = put_def(conn, "other", %{"subagents" => [sub("a")]})
  end
end
