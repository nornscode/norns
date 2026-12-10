# Sample data for the agent constellation screenshots.
alias Norns.{Agents, Realms, Runs, Tenants}

{:ok, tenant} = Tenants.create_tenant(%{name: "Demo", slug: "demo"})
{:ok, _} = Tenants.create_admin_key(tenant.id, "norns", token: "nrn_screenshot_admin")
{:ok, gh} = Realms.create_realm(tenant.id, %{name: "GoodHype"})
{:ok, mimir_realm} = Realms.create_realm(tenant.id, %{name: "Mimir"})

agent = fn realm, name, allowed ->
  config = if allowed == [], do: %{}, else: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => allowed}}
  attrs = %{tenant_id: tenant.id, name: name, system_prompt: "You are #{name}.", status: "idle", model_config: config}
  attrs = if realm, do: Map.put(attrs, :realm_id, realm.id), else: attrs
  {:ok, a} = Agents.create_agent(attrs)
  a
end

launch = fn parent, child, n ->
  {:ok, root} = Runs.create_run(%{tenant_id: tenant.id, agent_id: parent.id, trigger_type: "message", status: "completed"})

  for _ <- 1..n do
    {:ok, _} =
      Runs.create_run(%{tenant_id: tenant.id, agent_id: child.id, trigger_type: "subagent", status: "completed", parent_run_id: root.id, depth: 1})
  end
end

# GoodHype: one coach and its crew.
coach = agent.(gh, "goodhype-coach", ~w(audience-analyst post-drafter reply-scout))
analyst = agent.(gh, "audience-analyst", [])
drafter = agent.(gh, "post-drafter", ~w(style-checker))
scout = agent.(gh, "reply-scout", [])
checker = agent.(gh, "style-checker", [])
_digest = agent.(gh, "weekly-digest", [])
launch.(coach, analyst, 14)
launch.(coach, drafter, 9)
launch.(drafter, checker, 21)
_ = scout

# Default realm: Fulla launches its reviewer in open mode.
fulla = agent.(nil, "fulla", [])
reviewer = agent.(nil, "fulla-reviewer", [])
launch.(fulla, reviewer, 5)

agent.(mimir_realm, "mimir", [])

File.write!("shots-ids.json", Jason.encode!(%{realm: gh.id, coach: coach.id, drafter: drafter.id}))
