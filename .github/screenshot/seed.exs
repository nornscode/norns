alias Norns.{Accounts, Agents, Subagents}
{:ok, account} = Accounts.create_account(%{name: "Demo", slug: "demo"})
{:ok, _} = Accounts.create_admin_key(account.id, "norns", token: "nrn_screenshot_admin")
{:ok, fulla} = Agents.create_agent(account.id, %{name: "Fulla", slug: "fulla"})
for name <- ["fulla", "fulla-social", "pls", "pls-social"] do
  {:ok, _} = Subagents.create_subagent(%{account_id: account.id, agent_id: fulla.id, name: name, system_prompt: "p", status: "idle"})
end
File.mkdir_p!("shots")
File.write!("shots/ids.json", Jason.encode!(%{}))
# rename
