defmodule NornsWeb.AgentDefinitionTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.{Subagents, Agents, Runs}

  setup %{conn: conn} do
    account = create_account()
    %{conn: authenticated_conn(conn, account), account: account}
  end

  defp sub(name, extra \\ %{}), do: Map.merge(%{"name" => name, "system_prompt" => "You are #{name}."}, extra)

  defp put_def(conn, agent, body), do: conn |> put("/api/v2/agents/#{agent}", body) |> json_response(200)

  test "the first push creates the realm, its agents and version 1", %{conn: conn, account: account} do
    body = %{
      "name" => "Fulla",
      "subagents" => [sub("fulla"), sub("fulla-reminder"), sub("fulla-group-a", %{"family" => "fulla-group"})],
      "channels" => [%{"name" => "signal", "to" => ["fulla", "fulla-group-a"]}]
    }

    %{"data" => data} = put_def(conn, "fulla", body)

    assert %{"version" => 1, "changed" => true, "agent" => %{"slug" => "fulla", "name" => "Fulla"}} = data
    assert data["subagents"] |> Enum.map(& &1["name"]) == ["fulla", "fulla-group-a", "fulla-reminder"]
    assert Enum.all?(data["subagents"], &(&1["definition_version"] == 1))

    agent = Agents.get_agent_by_slug(account.id, "fulla")
    assert %{family: "fulla-group"} = Subagents.get_subagent_by_name(account.id, "fulla-group-a")
    assert [%{"name" => "signal", "to" => ["fulla", "fulla-group-a"]}] = Agents.Definition.channels(agent.id)

    # The same push again changes nothing and makes no version.
    assert %{"data" => %{"version" => 1, "changed" => false}} = put_def(conn, "fulla", body)
  end

  test "a push that leaves out role and purpose keeps the ones set on the dashboard", %{conn: conn, account: account} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder")]})
    reminder = Subagents.get_subagent_by_name(account.id, "fulla-reminder")
    {:ok, _} = Subagents.update_subagent(reminder, %{role: "entry_point", purpose: "Reminds."})

    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder", %{"system_prompt" => "Remind."})]})

    assert %{role: "entry_point", purpose: "Reminds.", system_prompt: "Remind."} = Subagents.get_subagent_by_name(account.id, "fulla-reminder")
  end

  test "a change is the next version with a diff; a dropped agent is archived", %{conn: conn, account: account} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder"), sub("fulla-watch")]})
    loose = create_subagent(account, %{name: "made-by-hand", agent_id: Agents.get_agent_by_slug(account.id, "fulla").id})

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

    refute Subagents.get_subagent_by_name(account.id, "fulla-watch")
    # Never declared, never touched.
    assert Subagents.get_subagent_by_name(account.id, loose.name)

    # Runs record the version their subagent was on.
    reminder = Subagents.get_subagent_by_name(account.id, "fulla-reminder")
    {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: reminder.id, trigger_type: "message"})
    assert run.definition_version == 2

    assert %{"data" => [%{"number" => 2}, %{"number" => 1, "summary" => "added fulla, fulla-reminder, fulla-watch" <> _}]} =
             conn |> get("/api/v2/agents/fulla/versions") |> json_response(200)

    assert %{"data" => %{"number" => 2, "definition" => %{"subagents" => [_, _, _]}}} =
             conn |> get("/api/v2/agents/fulla/definition") |> json_response(200)
  end

  test "rejects bad definitions and writes nothing", %{conn: conn, account: account} do
    assert %{"error" => %{"subagents" => _}} =
             conn |> put("/api/v2/agents/fulla", %{"subagents" => [%{"name" => "x"}]}) |> json_response(422)

    assert %{"error" => %{"channels" => _}} =
             conn
             |> put("/api/v2/agents/fulla", %{"subagents" => [sub("a")], "channels" => [%{"name" => "web", "to" => ["b"]}]})
             |> json_response(422)

    create_subagent(account, %{name: "taken"})

    assert %{"error" => %{"subagents" => ["already used in another realm: taken"]}} =
             conn |> put("/api/v2/agents/fulla", %{"subagents" => [sub("taken")]}) |> json_response(422)

    refute Subagents.get_subagent_by_name(account.id, "a")
    # The push would have created fulla; refused, it leaves no Agent behind.
    refute Agents.get_agent_by_slug(account.id, "fulla")
  end

  test "a key limited to other realms can't push or create a realm", %{conn: conn, account: account} do
    {:ok, other} = Agents.create_agent(account.id, %{"name" => "Other"})
    {:ok, key} = Norns.Accounts.create_api_key(account.id, %{name: "narrow", scope: %{"kind" => "api", "agents" => [other.id]}})
    conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer #{key.token}")

    assert conn |> put("/api/v2/agents/fulla", %{"subagents" => [sub("a")]}) |> json_response(404)
    assert %{"data" => %{"version" => 1}} = put_def(conn, "other", %{"subagents" => [sub("a")]})
  end

  test "DELETE archives an agent with subagents, and a push brings it back", %{conn: conn, account: account} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder")]})
    agent = Agents.get_agent_by_slug(account.id, "fulla")

    assert conn |> delete("/api/v2/agents/fulla") |> response(204)
    assert Agents.get_agent(account.id, agent.id).archived_at
    refute conn |> get("/api/v2/agents") |> json_response(200) |> Map.fetch!("data") |> Enum.any?(&(&1["slug"] == "fulla"))
    assert Subagents.list_subagents(account.id, [agent.id]) == []

    %{"data" => data} = put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder")]})
    assert data["agent"]["archived_at"] == nil
    assert data["subagents"] |> Enum.map(& &1["name"]) == ["fulla", "fulla-reminder"]
    assert Agents.get_agent(account.id, agent.id).archived_at == nil
  end

  test "an archived subagent's name is free for another agent", %{conn: conn, account: account} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla"), sub("fulla-reminder")]})
    old = Subagents.get_subagent_by_name(account.id, "fulla-reminder")

    # While it is live, the name is taken.
    assert %{"error" => %{"subagents" => [_]}} = conn |> put("/api/v2/agents/pls", %{"subagents" => [sub("fulla-reminder")]}) |> json_response(422)

    assert conn |> delete("/api/v2/agents/fulla") |> response(204)

    %{"data" => data} = put_def(conn, "pls", %{"subagents" => [sub("fulla-reminder")]})
    [%{"id" => new_id}] = data["subagents"]
    assert new_id != old.id
    assert Subagents.get_subagent!(old.id).archived_at
  end

  test "archived agents are listed on request and restored over the API", %{conn: conn, account: account} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla")]})
    assert conn |> delete("/api/v2/agents/fulla") |> response(204)

    assert [%{"slug" => "fulla"}] = conn |> get("/api/v2/agents?archived=true") |> json_response(200) |> Map.fetch!("data")

    assert %{"data" => %{"slug" => "fulla", "archived_at" => nil, "restored" => ["fulla"]}} =
             conn |> post("/api/v2/agents/fulla/restore") |> json_response(200)

    fulla = Subagents.get_subagent_by_name(account.id, "fulla")
    assert conn |> delete("/api/v2/subagents/#{fulla.id}") |> response(204)
    assert %{"data" => %{"name" => "fulla"}} = conn |> post("/api/v2/subagents/#{fulla.id}/restore") |> json_response(200)
    assert Subagents.get_subagent!(fulla.id).archived_at == nil
  end

  test "PATCH renames an agent, and pushes follow the new slug", %{conn: conn, account: account} do
    put_def(conn, "fulla", %{"subagents" => [sub("fulla")]})
    agent = Agents.get_agent_by_slug(account.id, "fulla")

    assert %{"data" => %{"slug" => "pls", "name" => "pls"}} =
             conn |> patch("/api/v2/agents/fulla", %{"name" => "pls", "slug" => "pls"}) |> json_response(200)

    %{"data" => data} = put_def(conn, "pls", %{"subagents" => [sub("pls")]})
    assert data["agent"]["id"] == agent.id
    assert data["subagents"] |> Enum.map(& &1["name"]) == ["pls"]
    assert Subagents.get_subagent_by_name(account.id, "fulla") == nil
  end
end
