# Sample data for the realms & keys screenshot.
alias Norns.{Agents, Realms, Tenants}

{:ok, tenant} = Tenants.create_tenant(%{name: "Demo", slug: "demo"})
{:ok, _} = Tenants.create_admin_key(tenant.id, "norns", token: "nrn_screenshot_admin")
{:ok, gh} = Realms.create_realm(tenant.id, %{name: "GoodHype"})
{:ok, _} = Realms.create_realm(tenant.id, %{name: "Outreach"})

for name <- ~w(fulla fulla-reviewer) do
  {:ok, _} = Agents.create_agent(%{tenant_id: tenant.id, name: name, system_prompt: "p", status: "idle"})
end

{:ok, _} = Agents.create_agent(%{tenant_id: tenant.id, realm_id: gh.id, name: "goodhype-coach", system_prompt: "p", status: "idle"})
{:ok, _} = Tenants.create_api_key(tenant.id, %{name: "goodhype-prod", scope: %{"kind" => "api", "realms" => ["goodhype"]}})
{:ok, gard} = Norns.Gards.create_gard(%{tenant_id: tenant.id, name: "bubbo-box"})
{:ok, _} = Tenants.create_api_key(tenant.id, %{name: "bubbo-worker", scope: %{"kind" => "worker", "gard_id" => gard.id, "capabilities" => ["tools"]}})
