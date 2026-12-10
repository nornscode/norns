alias Norns.{Agents, Realms, Tenants}
{:ok, tenant} = Tenants.create_tenant(%{name: "Demo", slug: "demo"})
{:ok, _} = Tenants.create_admin_key(tenant.id, "norns", token: "nrn_screenshot_admin")
{:ok, _} = Realms.create_realm(tenant.id, %{name: "GoodHype"})
for name <- ~w(fulla fulla-reviewer goodhype-coach) do
  {:ok, _} = Agents.create_agent(%{tenant_id: tenant.id, name: name, system_prompt: "p", status: "idle"})
end
