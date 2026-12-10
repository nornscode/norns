# Rerun: graph roles from front doors (PR 100).
# Sample data for the run story and live realm screenshots: a Fulla-like
# realm where a Signal message fanned out across sub-agents over three days.
import Ecto.Query
alias Norns.{Agents, Realms, Repo, Runs, Tenants}
alias Norns.Runs.Run

{:ok, tenant} = Tenants.create_tenant(%{name: "Demo", slug: "demo"})
{:ok, _} = Tenants.create_admin_key(tenant.id, "norns", token: "nrn_screenshot_admin")
{:ok, realm} = Realms.create_realm(tenant.id, %{name: "Fulla"})

agent = fn name, subs ->
  config = if subs == [], do: %{}, else: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => subs}}
  {:ok, a} = Agents.create_agent(%{tenant_id: tenant.id, realm_id: realm.id, name: name, system_prompt: "p", status: "idle", model_config: config})
  a
end

fulla = agent.("fulla", ["fulla-reader", "fulla-watch"])
reader = agent.("fulla-reader", [])
reminder = agent.("fulla-reminder", [])
watch = agent.("fulla-watch", [])
social = agent.("fulla-social", [])

now = DateTime.utc_now()

run = fn a, attrs, ago_minutes ->
  {:ok, r} = Runs.create_run(Map.merge(%{tenant_id: tenant.id, agent_id: a.id, trigger_type: "message", status: "completed", input_tokens: 4200, output_tokens: 310}, attrs))
  at = DateTime.add(now, -ago_minutes * 60, :second)
  Repo.update_all(from(x in Run, where: x.id == ^r.id), set: [inserted_at: at, updated_at: at])
  r
end

msg = &%{"user_message" => &1}

root = run.(fulla, %{input: msg.("Can you read the lease Dana sent and remind me before the deposit is due?"), origin: %{"kind" => "api", "source" => "signal"}}, 3 * 1440 + 40)
read = run.(reader, %{input: msg.("Summarize the lease PDF in Dana's email, flag dates and amounts"), parent_run_id: root.id, depth: 1, origin_run_id: root.id, origin: %{"kind" => "launch", "run_id" => root.id}}, 3 * 1440 + 39)
remind = run.(reminder, %{input: msg.("Remind Anson: lease deposit ($2,400) due Friday"), origin_run_id: root.id, origin: %{"kind" => "run", "run_id" => root.id}}, 3 * 1440 + 37)
back = run.(fulla, %{status: "running", input: msg.("Reminder: lease deposit ($2,400) due Friday"), origin_run_id: remind.id, origin: %{"kind" => "run", "run_id" => remind.id}}, 2)
_check = run.(watch, %{status: "running", input: msg.("Check whether the deposit payment cleared"), parent_run_id: back.id, depth: 1, origin_run_id: back.id, origin: %{"kind" => "launch", "run_id" => back.id}}, 1)

# Other traffic in the realm, so the graph has history.
for i <- 1..3 do
  r = run.(fulla, %{input: msg.("hey, what's on today?"), origin: %{"kind" => "api", "source" => "signal"}}, 600 + i * 90)
  run.(reader, %{input: msg.("Read today's calendar"), parent_run_id: r.id, depth: 1, origin_run_id: r.id, origin: %{"kind" => "launch", "run_id" => r.id}}, 600 + i * 90 - 1)
end

run.(social, %{status: "waiting", input: msg.("Draft a reply to the group about Saturday"), origin: %{"kind" => "api", "source" => "signal"}}, 5)

File.mkdir_p!("shots")
File.write!("shots/ids.json", Jason.encode!(%{realm: realm.id, fulla: fulla.id, reminder: reminder.id, remind_run: remind.id}))
