# Sample data for the archive screenshots: a live Fulla and pls, plus a stale
# Fulla copy left over from the fork.
alias Norns.{Accounts, Agents, Runs, Subagents}

{:ok, account} = Accounts.create_account(%{name: "Demo", slug: "demo"})
{:ok, _} = Accounts.create_admin_key(account.id, "norns", token: "nrn_screenshot_admin")

mk = fn agent, names ->
  for name <- names do
    {:ok, s} = Subagents.create_subagent(%{account_id: account.id, agent_id: agent.id, name: name, system_prompt: "p", status: "idle"})
    {:ok, _} = Runs.create_run(%{account_id: account.id, subagent_id: s.id, trigger_type: "message", status: "completed", input: %{"user_message" => "hi"}})
    s
  end
end

{:ok, fulla} = Agents.create_agent(account.id, %{name: "Fulla"})
{:ok, pls} = Agents.create_agent(account.id, %{name: "pls"})
{:ok, old} = Agents.create_agent(account.id, %{name: "Fulla (old)", slug: "fulla-old"})

[f | _] = mk.(fulla, ["fulla", "fulla-social", "fulla-reader"])
mk.(pls, ["pls", "pls-social"])
[stale | _] = mk.(old, ["old-fulla", "old-fulla-social", "old-fulla-reminder", "old-fulla-watch"])

{:ok, :archived} = Agents.delete_agent(account.id, old.id)
File.mkdir_p!("shots")
File.write!("shots/ids.json", Jason.encode!(%{old: old.id, stale: stale.id, fulla: f.id}))
