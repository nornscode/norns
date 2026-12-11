# Sample data for the Agents list screenshot.
alias Norns.{Accounts, Agents, Subagents}

{:ok, account} = Accounts.create_account(%{name: "deeptree", slug: "deeptree"})
{:ok, _} = Accounts.create_admin_key(account.id, "norns", token: "nrn_screenshot_admin")

sub = fn agent, name, role ->
  {:ok, _} = Subagents.create_subagent(%{account_id: account.id, agent_id: agent.id, name: name, system_prompt: "p", role: role})
end

{:ok, mimir} = Agents.create_agent(account.id, %{name: "Mimir"})
for n <- ~w(hello-bot mimir-agent norns-steward), do: sub.(mimir, n, "entry_point")
for n <- ~w(mimir-researcher mimir-writer mimir-critic), do: sub.(mimir, n, "subagent")

{:ok, fulla} = Agents.create_agent(account.id, %{name: "Fulla"})
for n <- ~w(fulla fulla-followup fulla-group-479cfdfa fulla-group-reminder fulla-mac-task fulla-meeting fulla-public fulla-sandbox), do: sub.(fulla, n, "entry_point")
for n <- 1..14, do: sub.(fulla, "fulla-helper-#{n}", "subagent")

{:ok, gh} = Agents.create_agent(account.id, %{name: "Goodhype"})
for n <- ~w(goodhype goodhype-daily-nudge goodhype-engagement-feed goodhype-scheduler goodhype-weekly-review), do: sub.(gh, n, "entry_point")
