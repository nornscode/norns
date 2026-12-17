defmodule NornsWeb.AgentLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Agents, Runs}

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, account: account}
  end

  defp constellation(account, attrs \\ %{}) do
    lead =
      create_subagent(account, Map.merge(%{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout", "scribe"]}}}, attrs))

    scout = create_subagent(account, %{name: "scout", agent_id: lead.agent_id})
    scribe = create_subagent(account, %{name: "scribe", agent_id: lead.agent_id})
    {:ok, parent} = Runs.create_run(%{account_id: account.id, subagent_id: lead.id, trigger_type: "external"})
    {:ok, _} = Runs.create_run(%{account_id: account.id, subagent_id: scout.id, trigger_type: "subagent", parent_run_id: parent.id, depth: 1})
    {lead, scout, scribe}
  end

  test "the agents list links to an agent's page, which draws its subagent graph", %{conn: conn, account: account} do
    {lead, _scout, _scribe} = constellation(account)
    loner = create_subagent(account, %{name: "loner"})
    agent = Agents.default_agent!(account.id)

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, ~s(a[href="/agents/#{agent.slug}"]))

    {:ok, view, html} = live(conn, "/agents/#{agent.slug}")
    assert html =~ "2 entry points"
    assert html =~ "2 subagents"

    for name <- ["lead", "scout", "scribe", "loner"] do
      assert has_element?(view, ~s(#agent-graph a[data-subagent="#{name}"]))
    end

    assert has_element?(view, ~s(#agent-graph a[href="/subagents/#{lead.id}"]), "entry point")
    assert has_element?(view, ~s(#agent-graph a[href="/subagents/#{loner.id}"]), "entry point")
    assert has_element?(view, ~s(#agent-graph a[data-subagent="scout"]), "sub-agent")
    # One launch observed (solid, counted), one allowed and never used (dashed).
    assert has_element?(view, "#agent-graph path[stroke-dasharray]")
    assert render(view) =~ ~r/(×|&times;)1/
  end

  test "lists the tools its subagents may use, by pack, and flags ones no live worker serves", %{conn: conn, account: account} do
    agent = Agents.default_agent!(account.id)
    t = fn name, pack -> %{"name" => name, "description" => name, "input_schema" => %{}, "pack" => pack} end

    :ok = Norns.Tools.WorkerTools.record(account.id, "bubbo", [t.("provision", "coding"), t.("ping", nil)])
    :ok = Norns.Workers.WorkerRegistry.register_worker(account.id, "bubbo", self(), [t.("provision", "coding"), t.("ping", nil)])
    on_exit(fn -> Norns.Workers.WorkerRegistry.unregister_worker(account.id, "bubbo") end)

    create_subagent(account, %{name: "coder", model_config: %{"tools" => %{"mode" => "allowlist", "packs" => ["coding", "mail"], "allowed_tools" => ["ping", "mac_exec"]}}})
    create_subagent(account, %{name: "open-one"})

    {:ok, view, _html} = live(conn, "/agents/#{agent.slug}")

    assert has_element?(view, "#agent-pack-coding", "provision")
    assert has_element?(view, "#agent-pack-coding", "coder")
    assert has_element?(view, "#agent-pack-coding a[href='/tools/provision?agent_id=#{agent.id}']")
    assert has_element?(view, "#agent-pack-mail", "no worker serves this pack")
    assert has_element?(view, "#agent-pack-none", "mac_exec")
    assert has_element?(view, "#agent-pack-none", "1 without a live worker")
    assert has_element?(view, "#open-subagents", "open-one")
  end

  test "a shared-workers Agent's subagents are never listed as offered every tool", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "demo", workers: "shared"})
    create_subagent(account, %{name: "no-list", agent_id: agent.id})

    {:ok, view, _html} = live(conn, "/agents/#{agent.slug}")

    refute has_element?(view, "#open-subagents")
    assert has_element?(view, "#workers-mode", "Each subagent gets only the tools it lists")
  end

  test "another account's agent redirects", %{conn: conn} do
    other = create_account()
    agent = Agents.default_agent!(other.id)
    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, "/agents/#{agent.id}")
  end

  test "the agent page lights up subagents and edges as runs move through them", %{conn: conn, account: account} do
    {lead, scout, _scribe} = constellation(account)
    agent = Agents.default_agent!(account.id)

    {:ok, view, _html} = live(conn, "/agents/#{agent.slug}")
    refute has_element?(view, ~s(#agent-graph a[data-active]))
    assert has_element?(view, "#agent-live", "Nothing running")

    {:ok, parent} = Runs.create_run(%{account_id: account.id, subagent_id: lead.id, trigger_type: "message", status: "running"})

    {:ok, child} =
      Runs.create_run(%{account_id: account.id, subagent_id: scout.id, trigger_type: "subagent", status: "running", parent_run_id: parent.id, origin_run_id: parent.id, depth: 1, origin: %{"kind" => "launch", "run_id" => parent.id}})

    Runs.broadcast_activity(child, :agent_started)
    # Skip the debounce.
    send(view.pid, :refresh)

    assert has_element?(view, ~s(#agent-graph a[data-subagent="lead"][data-active]), "1 running")
    assert has_element?(view, ~s(#agent-graph a[data-subagent="scout"][data-active]), "1 running")
    refute has_element?(view, ~s(#agent-graph a[data-subagent="scribe"][data-active]))
    assert has_element?(view, ~s(#agent-graph path[data-live-edge="#{lead.id}-#{scout.id}"]))
    assert has_element?(view, ~s(#agent-live a[href="/subagents/#{scout.id}/runs/#{child.id}"]), "from run ##{parent.id}")

    {:ok, _} = Runs.update_run(child, %{status: "completed"})
    {:ok, _} = Runs.update_run(parent, %{status: "waiting"})
    send(view.pid, :refresh)

    refute has_element?(view, ~s(#agent-graph a[data-subagent="scout"][data-active]))
    assert has_element?(view, ~s(#agent-graph a[data-subagent="lead"][data-active]), "1 waiting")
    refute has_element?(view, "#agent-graph path[data-live-edge]")
  end

  describe "pause and spend caps" do
    test "pause and resume from the Agent page", %{conn: conn, account: account} do
      create_subagent(account, %{name: "lead"})
      agent = Agents.default_agent!(account.id)

      {:ok, view, _html} = live(conn, "/agents/#{agent.slug}")
      refute has_element?(view, "#paused-badge")

      view |> element("#pause-agent") |> render_click()
      assert has_element?(view, "#paused-badge")
      assert has_element?(view, "#paused-banner")
      assert Norns.Agents.Control.paused?(Agents.get_agent(account.id, agent.id))

      {:ok, list, _} = live(conn, "/")
      assert has_element?(list, "#paused-#{agent.id}")

      view |> element("#resume-agent") |> render_click()
      refute has_element?(view, "#paused-badge")
    end

    test "set caps and see spend against them", %{conn: conn, account: account} do
      create_subagent(account, %{name: "lead"})
      agent = Agents.default_agent!(account.id)

      {:ok, view, _html} = live(conn, "/agents/#{agent.slug}")
      assert view |> element("#spend-hourly") |> render() =~ "no cap"

      view |> element("#edit-caps") |> render_click()
      view |> form("#caps-form", %{"hourly" => "1.5", "daily" => ""}) |> render_submit()

      assert view |> element("#spend-hourly") |> render() =~ "of $1.50 cap"
      assert view |> element("#spend-daily") |> render() =~ "no cap"
      assert Decimal.equal?(Agents.get_agent(account.id, agent.id).hourly_cap_usd, Decimal.new("1.5"))

      view |> element("#edit-caps") |> render_click()
      html = view |> form("#caps-form", %{"hourly" => "-2"}) |> render_submit()
      assert html =~ "hourly cap must be more than 0"
    end

    test "a spend-cap pause says when it lifts", %{conn: conn, account: account} do
      create_subagent(account, %{name: "lead"})
      agent = Agents.default_agent!(account.id)
      until = DateTime.add(DateTime.utc_now(), 1800, :second)
      {:ok, _} = Norns.Agents.Control.pause(agent, reason: "budget_exceeded", until: until)

      {:ok, view, _html} = live(conn, "/agents/#{agent.slug}")
      assert view |> element("#paused-banner") |> render() =~ "reached a spend cap"
      assert has_element?(view, "#paused-until")
    end
  end

  describe "asks from other agents" do
    test "shows doors and grants both ways, grants and revokes", %{conn: conn, account: account} do
      {:ok, family} = Agents.create_agent(account.id, %{name: "Family", slug: "family"})
      {:ok, sam} = Agents.create_agent(account.id, %{name: "Sam", slug: "sam"})
      {:ok, _} = Agents.Definition.push(account.id, family, %{"subagents" => [%{"name" => "manager", "system_prompt" => "x"}]})

      {:ok, _} =
        Agents.Definition.push(account.id, sam, %{
          "subagents" => [%{"name" => "sam-main", "system_prompt" => "x"}, %{"name" => "sam-family", "system_prompt" => "x"}],
          "doors" => [%{"name" => "family", "subagent" => "sam-family"}]
        })

      {:ok, view, html} = live(conn, "/agents/sam")
      assert html =~ "sam-family"
      assert has_element?(view, "#grants-in", "Nobody yet")

      view |> form("#grant-form", %{from: "family", door: "family"}) |> render_submit()
      assert has_element?(view, "#grants-in a[href='/agents/family']")

      {:ok, family_view, _} = live(conn, "/agents/family")
      assert has_element?(family_view, "#grants-out a[href='/agents/sam']")

      [grant] = Agents.Grants.list_incoming(sam)
      view |> element("#grant-#{grant.id} button") |> render_click()
      assert has_element?(view, "#grants-in", "Nobody yet")
    end

    test "an agent with no doors and no grants shows no section", %{conn: conn, account: account} do
      create_subagent(account, %{name: "solo"})
      {:ok, view, _} = live(conn, "/agents/#{Agents.default_agent!(account.id).slug}")
      refute has_element?(view, "#agent-asks")
    end
  end

  test "the workers section says who serves the Agent and switches it", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "demo-bot"})

    {:ok, view, html} = live(conn, "/agents/#{agent.slug}")
    assert html =~ "Own: only workers"
    assert has_element?(view, "#no-llm-worker")

    view |> element("#edit-workers") |> render_click()
    assert view |> form("#workers-form", %{"workers" => "shared"}) |> render_submit() =~ "Shared: the account"
    assert Agents.get_agent(account.id, agent.id).workers == "shared"
  end
end
