defmodule Norns.History.QueryTest do
  # The reader pool is its own login, so it only sees committed rows: these
  # tests write outside the sandbox and clean up after themselves.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Norns.{Accounts, Agents, Repo, Runs, Subagents}
  alias Norns.History.Query

  setup do
    fixtures =
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, account} = Accounts.create_account(%{name: "History", slug: "history-#{System.unique_integer([:positive])}"})
        {:ok, other_agent} = Agents.create_agent(account.id, %{name: "other", slug: "other"})
        {:ok, other_account} = Accounts.create_account(%{name: "Other", slug: "other-#{System.unique_integer([:positive])}"})

        mine = subagent(account.id, "steward", nil)
        theirs = subagent(account.id, "outsider", other_agent.id)
        foreign = subagent(other_account.id, "foreign", nil)

        for {s, text} <- [{mine, "my words"}, {theirs, "their words"}, {foreign, "foreign words"}] do
          {:ok, run} = Runs.create_run(%{account_id: s.account_id, subagent_id: s.id, trigger_type: "message", status: "completed", input: %{"user_message" => text}})
          {:ok, _} = Runs.append_event(run, %{event_type: "user_message", payload: %{"content" => text, "step" => 0}})
        end

        %{account: account, other_account: other_account, mine: mine}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        for id <- [fixtures.account.id, fixtures.other_account.id] do
          Repo.query!("DELETE FROM run_events WHERE account_id = $1", [id])
          Repo.query!("DELETE FROM runs WHERE account_id = $1", [id])
          Repo.query!("DELETE FROM subagents WHERE account_id = $1", [id])
          Repo.query!("DELETE FROM agents WHERE account_id = $1", [id])
          Repo.query!("DELETE FROM accounts WHERE id = $1", [id])
        end
      end)
    end)

    Map.put(fixtures, :scope, [fixtures.mine.agent_id])
  end

  defp subagent(account_id, name, agent_id) do
    attrs = %{account_id: account_id, name: name, system_prompt: "x", status: "idle"}
    attrs = if agent_id, do: Map.put(attrs, :agent_id, agent_id), else: attrs
    {:ok, s} = Subagents.create_subagent(attrs)
    s
  end

  defp run(ctx, sql), do: Sandbox.unboxed_run(Repo, fn -> Query.run(ctx.account.id, sql, ctx.scope) end)

  test "is available in test", do: assert(Query.available?())

  test "reads only the Agent's own rows", ctx do
    assert {:ok, %{"columns" => ["subagent", "task"], "rows" => [["steward", "my words"]]}} =
             run(ctx, "SELECT subagent, task FROM runs")

    assert {:ok, %{"rows" => [["my words"]]}} = run(ctx, "SELECT text FROM events WHERE event_type = 'user_message';")
    assert {:ok, %{"rows" => [[1]]}} = run(ctx, "select count(*)::int from subagents")
  end

  test "cannot read tables or the grants", ctx do
    assert {:error, msg} = run(ctx, "SELECT * FROM public.runs")
    assert msg =~ "permission denied"
    assert {:error, msg} = run(ctx, "SELECT * FROM history.grants")
    assert msg =~ "permission denied"
    assert {:error, _} = run(ctx, "SELECT * FROM accounts")
  end

  test "cannot write or run a second statement", ctx do
    assert {:error, _} = run(ctx, "SELECT 1; DELETE FROM runs")
    assert {:error, _} = run(ctx, "WITH d AS (DELETE FROM runs RETURNING id) SELECT * FROM d")
  end

  test "a forged token sees nothing", ctx do
    assert {:ok, %{"rows" => [[0]]}} =
             run(ctx, "SELECT count(*)::int FROM (SELECT set_config('norns.history_token', 'guess', true)) t, runs")
  end

  test "times out a slow query", ctx do
    assert {:error, msg} = run(ctx, "SELECT pg_sleep(10)")
    assert msg =~ "statement timeout"
  end

  test "leaves no grant behind", ctx do
    run(ctx, "SELECT 1")
    assert %{rows: [[0]]} = Sandbox.unboxed_run(Repo, fn -> Repo.query!("SELECT count(*) FROM history.grants") end)
  end

  test "caps rows", ctx do
    assert {:ok, %{"rows" => rows, "truncated" => true}} = run(ctx, "SELECT generate_series(1, 500)")
    assert length(rows) == 100
  end
end
