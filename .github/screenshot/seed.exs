alias Norns.{Agents, Runs, Tenants}

{:ok, tenant} = Tenants.create_tenant(%{name: "Demo", slug: "demo"})
{:ok, _} = Tenants.create_admin_key(tenant.id, "norns", token: "nrn_screenshot_admin")
{:ok, agent} = Agents.create_agent(%{tenant_id: tenant.id, name: "reminders", system_prompt: "p", status: "idle"})

{:ok, run} =
  Runs.create_run(%{
    tenant_id: tenant.id,
    agent_id: agent.id,
    trigger_type: "message",
    status: "completed",
    input: %{"user_message" => "What: pick up some breathright strips. Due: tomorrow 9am"},
    output: "Reminder set for tomorrow at 9:00."
  })

IO.puts("RUN #{run.id} AGENT #{agent.id}")
File.write!("seed_ids", "#{agent.id} #{run.id}")
