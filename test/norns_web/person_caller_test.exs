defmodule NornsWeb.PersonCallerTest do
  @moduledoc """
  An app's key that acts for people names the person a run is for; the run's
  caller is that person, under the key's name. Other keys can't.
  """

  use NornsWeb.ConnCase, async: false

  alias Norns.{Accounts, Agents}
  alias Norns.Runs.Caller
  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    account = create_account()
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Builder"})
    subagent = create_subagent(account, %{agent_id: agent.id})

    {:ok, app} =
      Accounts.create_api_key(account.id, %{
        name: "builder-app",
        scope: %{"kind" => "api", "agents" => [agent.id], "acts_for_people" => true}
      })

    {:ok, plain} = Accounts.create_api_key(account.id, %{name: "plain", scope: %{"kind" => "api", "agents" => [agent.id]}})

    with_key = fn key ->
      conn |> put_req_header("authorization", "Bearer #{key.token}") |> put_req_header("content-type", "application/json")
    end

    %{account: account, agent: agent, subagent: subagent, app: with_key.(app), plain: with_key.(plain), app_key: app}
  end

  test "the scope flag is stored and checked", %{account: account} do
    {:ok, key} =
      Accounts.create_api_key(account.id, %{name: "c", scope: %{kind: "api", agents: "created", acts_for_people: true}})

    assert key.scope == %{"kind" => "api", "agents" => "created", "acts_for_people" => true}
    assert Accounts.ApiKey.creator?(key) and Accounts.ApiKey.acts_for_people?(key)

    {:ok, plain} = Accounts.create_api_key(account.id, %{name: "d", scope: %{kind: "api", acts_for_people: false}})
    assert plain.scope == %{"kind" => "api", "agents" => "all"}
    refute Accounts.ApiKey.acts_for_people?(plain)

    assert {:error, cs} = Accounts.create_api_key(account.id, %{name: "e", scope: %{kind: "api", acts_for_people: "yes"}})
    assert Keyword.has_key?(cs.errors, :scope)
  end

  test "the run acts for the person the app named", %{app: conn, account: account, subagent: subagent} do
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

    %{"run_id" => run_id} =
      conn
      |> post("/api/v2/subagents/#{subagent.id}/messages", %{
        "content" => "build me a digest",
        "conversation_key" => "user_42",
        "caller" => %{"id" => "user_42", "name" => "Dana"}
      })
      |> json_response(202)

    run = Norns.Runs.get_run!(run_id)
    assert run.origin["person"] == %{"id" => "user_42", "name" => "Dana"}

    assert run.caller == %{
             "kind" => "person",
             "id" => "builder-app:user_42",
             "name" => "Dana",
             "via" => "api",
             "api_key" => "builder-app"
           }

    assert Caller.principal(run.caller)["id"] == "builder-app:user_42"

    Process.sleep(100)
    Norns.Subagents.Registry.stop_subagent(account.id, subagent.id, "user_42")
  end

  test "the app can vouch for the person's email", %{app: conn, account: account, subagent: subagent} do
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

    %{"run_id" => run_id} =
      conn
      |> post("/api/v2/subagents/#{subagent.id}/messages", %{
        "content" => "hi",
        "conversation_key" => "user_43",
        "caller" => %{"id" => "user_43", "name" => "Ana", "email" => " Ana@Example.com "}
      })
      |> json_response(202)

    run = Norns.Runs.get_run!(run_id)
    assert run.origin["person"]["email"] == "ana@example.com"
    assert run.caller["email"] == "ana@example.com"
    assert Caller.principal(run.caller)["email"] == "ana@example.com"

    Process.sleep(100)
    Norns.Subagents.Registry.stop_subagent(account.id, subagent.id, "user_43")
  end

  test "a key that doesn't act for people can't name one", %{plain: conn, subagent: subagent} do
    assert %{"error" => "forbidden"} =
             conn
             |> post("/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hi", "caller" => %{"id" => "u1"}})
             |> json_response(403)
  end

  test "a malformed caller is refused", %{app: conn, subagent: subagent} do
    for caller <- [%{"id" => ""}, %{"name" => "x"}, "u1", %{"id" => String.duplicate("a", 129)}, %{"id" => "u", "name" => 5},
                   %{"id" => "u", "email" => "not an address"}, %{"id" => "u", "email" => 7}] do
      assert %{"error" => %{"caller" => [_]}} =
               conn
               |> post("/api/v2/subagents/#{subagent.id}/messages", %{"content" => "hi", "caller" => caller})
               |> json_response(422)
    end
  end

  test "working as a user's creator key, the app still names the user", %{conn: conn, account: account, agent: agent} do
    {:ok, app} =
      Accounts.create_api_key(account.id, %{
        name: "minting-app",
        scope: %{"kind" => "api", "agents" => [agent.id], "acts_for_people" => true, "mints_creator_keys" => true}
      })

    {:ok, user_key} = Accounts.mint_creator_key(app, "user-1")
    {:ok, theirs} = Agents.create_agent(account.id, %{name: "Digest"}, created_by_key_id: user_key.id)
    subagent = create_subagent(account, %{agent_id: theirs.id})
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn", usage: %{input_tokens: 1, output_tokens: 1}}])

    %{"run_id" => run_id} =
      conn
      |> put_req_header("authorization", "Bearer #{app.token}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("norns-creator-key", "user-1")
      |> post("/api/v2/subagents/#{subagent.id}/messages", %{content: "hi", caller: %{id: "1"}})
      |> json_response(202)

    assert %{"kind" => "person", "id" => "minting-app:1"} = Norns.Repo.get!(Norns.Runs.Run, run_id).caller
  end
end
