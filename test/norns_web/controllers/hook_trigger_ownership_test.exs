defmodule NornsWeb.HookTriggerOwnershipTest do
  @moduledoc """
  Account and Agent boundaries for hooks and triggers over the API: two
  accounts, and two Agents within one account behind a key scoped to one.
  A reference outside the caller's reach reads as not found and changes
  nothing; the same owner's paths keep working.
  """

  use NornsWeb.ConnCase, async: false

  import Ecto.Query

  alias Norns.{Accounts, Agents, Connections, Hooks, Repo, Runs, Triggers}
  alias Norns.Hooks.Hook
  alias Norns.Triggers.Trigger

  setup %{conn: conn} do
    account = create_account()
    n = System.unique_integer([:positive])
    {:ok, mine} = Agents.create_agent(account.id, %{name: "Mine", slug: "mine-#{n}"})
    {:ok, theirs} = Agents.create_agent(account.id, %{name: "Theirs", slug: "theirs-#{n}"})
    {:ok, key} = Accounts.create_api_key(account.id, %{name: "mine", scope: %{"kind" => "api", "agents" => [mine.id]}})

    own = create_subagent(account, %{name: "own-#{n}", agent_id: mine.id})
    other = create_subagent(account, %{name: "other-#{n}", agent_id: theirs.id})

    scoped =
      conn
      |> put_req_header("authorization", "Bearer #{key.token}")
      |> put_req_header("content-type", "application/json")

    %{
      account: account,
      mine: mine,
      theirs: theirs,
      own: own,
      other: other,
      scoped: scoped,
      admin: authenticated_conn(conn, account)
    }
  end

  # Older data, or a write around the changesets, can hold a row whose account
  # does not own its subagent. Postgres refuses such a write now; deferring the
  # check inside the test's own (rolled back) transaction writes one anyway.
  defp allow_legacy_rows do
    Repo.query!("SET CONSTRAINTS hooks_subagent_account_fkey, triggers_subagent_account_fkey DEFERRED")
  end

  defp legacy_hook!(account, subagent) do
    allow_legacy_rows()
    token = "legacy-#{System.unique_integer([:positive])}"
    Repo.insert!(%Hook{account_id: account.id, subagent_id: subagent.id, name: "legacy", token: token, token_hash: Hook.hash(token)})
  end

  defp hook!(account, subagent) do
    {:ok, hook} = Hooks.create_hook(%{account_id: account.id, subagent_id: subagent.id, name: "h-#{System.unique_integer([:positive])}"})
    hook
  end

  defp trigger!(account, subagent, attrs \\ %{}) do
    {:ok, trigger} =
      Triggers.create_trigger(
        Map.merge(
          %{account_id: account.id, subagent_id: subagent.id, name: "t-#{System.unique_integer([:positive])}", cron: "0 9 * * *", message: "go"},
          attrs
        )
      )

    trigger
  end

  describe "hooks behind a key scoped to one Agent" do
    test "create points only at the key's Agents", %{scoped: conn, own: own, other: other} do
      assert %{"error" => %{"subagent_id" => _}} =
               json_response(post(conn, "/api/v2/hooks", %{subagent_id: other.id, name: "x"}), 422)

      refute Repo.exists?(from h in Hook, where: h.subagent_id == ^other.id)

      assert %{"data" => %{"id" => _}} = json_response(post(conn, "/api/v2/hooks", %{subagent_id: own.id, name: "y"}), 201)
    end

    test "another Agent's hook is not found and stays as it was", %{scoped: conn, account: account, own: own, other: other} do
      theirs = hook!(account, other)
      ours = hook!(account, own)

      assert [%{"id" => id}] = json_response(get(conn, "/api/v2/hooks"), 200)["data"]
      assert id == ours.id

      assert json_response(get(conn, "/api/v2/hooks/#{theirs.id}"), 404)
      assert json_response(patch(conn, "/api/v2/hooks/#{theirs.id}", %{enabled: false, name: "taken"}), 404)
      assert json_response(delete(conn, "/api/v2/hooks/#{theirs.id}"), 404)

      after_ = Repo.reload!(theirs)
      assert after_.enabled and after_.name == theirs.name
    end

    test "an update cannot move a hook to another subagent or account", %{scoped: conn, account: account, own: own, other: other} do
      ours = hook!(account, own)
      elsewhere = create_account()

      assert json_response(
               patch(conn, "/api/v2/hooks/#{ours.id}", %{subagent_id: other.id, account_id: elsewhere.id, name: "renamed"}),
               200
             )

      after_ = Repo.reload!(ours)
      assert after_.subagent_id == own.id and after_.account_id == account.id and after_.name == "renamed"
    end
  end

  describe "triggers behind a key scoped to one Agent" do
    test "another Agent's trigger is not found, not fired and stays as it was", ctx do
      %{scoped: conn, account: account, own: own, other: other} = ctx
      theirs = trigger!(account, other)
      ours = trigger!(account, own)

      assert [%{"id" => id}] = json_response(get(conn, "/api/v2/triggers"), 200)["data"]
      assert id == ours.id
      assert [] = json_response(get(conn, "/api/v2/triggers?subagent_id=#{other.id}"), 200)["data"]

      assert json_response(get(conn, "/api/v2/triggers/#{theirs.id}"), 404)
      assert json_response(patch(conn, "/api/v2/triggers/#{theirs.id}", %{message: "hijacked"}), 404)
      assert json_response(post(conn, "/api/v2/triggers/#{theirs.id}/fire", %{}), 404)
      assert json_response(delete(conn, "/api/v2/triggers/#{theirs.id}"), 404)

      assert Repo.reload!(theirs).message == "go"
      assert Runs.list_runs(other.id) == []
    end

    test "an update cannot move a trigger to another subagent or account", %{scoped: conn, account: account, own: own, other: other} do
      ours = trigger!(account, own)
      elsewhere = create_account()

      assert json_response(
               patch(conn, "/api/v2/triggers/#{ours.id}", %{subagent_id: other.id, account_id: elsewhere.id, message: "new"}),
               200
             )

      after_ = Repo.reload!(ours)
      assert after_.subagent_id == own.id and after_.account_id == account.id and after_.message == "new"
    end

    test "post_to takes only a connection the trigger's Agent may use", %{scoped: conn, account: account, own: own, mine: mine, theirs: theirs} do
      {:ok, kept} =
        Connections.create_connection(
          %{"account_id" => account.id, "name" => "theirs-slack", "connector" => "slack", "agent_id" => theirs.id},
          %{"bot_token" => "xoxb-1", "app_token" => "xapp-1"}
        )

      {:ok, _ours} =
        Connections.create_connection(
          %{"account_id" => account.id, "name" => "mine-slack", "connector" => "slack", "agent_id" => mine.id},
          %{"bot_token" => "xoxb-2", "app_token" => "xapp-2"}
        )

      body = %{subagent_id: own.id, name: "brief", cron: "0 8 * * *", message: "brief"}

      assert %{"error" => %{"post_to" => _}} =
               json_response(post(conn, "/api/v2/triggers", Map.put(body, :post_to, %{connection: kept.id, chat: "C1"})), 422)

      assert %{"data" => %{"id" => id}} =
               json_response(post(conn, "/api/v2/triggers", Map.put(body, :post_to, %{connection: "mine-slack", chat: "C1"})), 201)

      assert %{"error" => %{"post_to" => _}} =
               json_response(patch(conn, "/api/v2/triggers/#{id}", %{post_to: %{connection: "theirs-slack", chat: "C2"}}), 422)
    end
  end

  describe "across accounts" do
    test "an account's key cannot read, change or fire another account's hooks and triggers", %{admin: conn} do
      elsewhere = create_account()
      sub = create_subagent(elsewhere)
      hook = hook!(elsewhere, sub)
      trigger = trigger!(elsewhere, sub)

      assert [] = json_response(get(conn, "/api/v2/hooks"), 200)["data"]
      assert json_response(get(conn, "/api/v2/hooks/#{hook.id}"), 404)
      assert json_response(patch(conn, "/api/v2/hooks/#{hook.id}", %{enabled: false}), 404)
      assert json_response(delete(conn, "/api/v2/hooks/#{hook.id}"), 404)

      assert json_response(get(conn, "/api/v2/triggers/#{trigger.id}"), 404)
      assert json_response(patch(conn, "/api/v2/triggers/#{trigger.id}", %{message: "x"}), 404)
      assert json_response(post(conn, "/api/v2/triggers/#{trigger.id}/fire", %{}), 404)
      assert json_response(delete(conn, "/api/v2/triggers/#{trigger.id}"), 404)

      assert Repo.reload!(hook).enabled
      assert Repo.reload!(trigger).message == "go"
      assert Runs.list_runs(sub.id) == []
    end

    test "a hook row whose account does not own its subagent accepts no delivery", %{conn: conn, account: account} do
      elsewhere = create_account()
      victim = create_subagent(elsewhere)

      # A row the changesets refuse today, as older data or a direct write could leave it.
      hook = legacy_hook!(account, victim)

      conn = conn |> put_req_header("content-type", "application/json") |> post("/api/v2/hooks/#{hook.token}", %{"text" => "hi"})
      assert json_response(conn, 404)

      assert Runs.list_runs(victim.id) == []
      assert Repo.aggregate(from(r in Norns.Runs.Run, where: r.account_id == ^account.id), :count) == 0
      assert Repo.aggregate("held_messages", :count) == 0
    end

    test "forking a run whose subagent is in another account is not found and writes nothing", %{admin: conn, account: account} do
      victim = create_subagent(create_account())

      run =
        Repo.insert!(%Norns.Runs.Run{account_id: account.id, subagent_id: victim.id, agent_id: victim.agent_id, trigger_type: "message", status: "completed", input: %{}})

      {:ok, _} = Runs.append_event(run, %{event_type: "run_started", source: "system"})
      before = for t <- ~w(subagents conversations runs run_events), do: Repo.aggregate(t, :count)

      assert json_response(post(conn, "/api/v2/runs/#{run.id}/fork", %{step: 0}), 404)
      assert json_response(post(conn, "/api/v2/runs/#{run.id}/fork", %{step: 0, system_prompt: "variant"}), 404)
      assert before == for(t <- ~w(subagents conversations runs run_events), do: Repo.aggregate(t, :count))
    end

    test "retrying a run whose subagent is in another account is not found and starts nothing", %{admin: conn, account: account} do
      victim = create_subagent(create_account())

      run =
        Repo.insert!(%Norns.Runs.Run{
          account_id: account.id,
          subagent_id: victim.id,
          agent_id: victim.agent_id,
          trigger_type: "message",
          status: "failed",
          input: %{"user_message" => "go"}
        })

      before = for t <- ~w(conversations runs run_events), do: Repo.aggregate(t, :count)

      assert json_response(post(conn, "/api/v2/runs/#{run.id}/retry", %{}), 404) == %{"error" => "not found"}
      assert before == for(t <- ~w(conversations runs run_events), do: Repo.aggregate(t, :count))
    end

    test "a mismatched trigger row is never fired by hand", %{admin: conn, account: account} do
      victim = create_subagent(create_account())
      allow_legacy_rows()
      trigger = Repo.insert!(%Trigger{account_id: account.id, subagent_id: victim.id, name: "legacy", cron: "* * * * *", message: "go"})

      assert json_response(post(conn, "/api/v2/triggers/#{trigger.id}/fire", %{}), 404)
      assert Runs.list_runs(victim.id) == []
    end
  end
end
