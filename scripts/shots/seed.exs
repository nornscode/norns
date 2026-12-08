# Temporary: seeds realms, gards and a serverless worker for PR screenshots.
{:ok, tenant} = Norns.Tenants.create_tenant(%{name: "Demo", slug: "demo", api_keys: %{"norns" => "shots-key"}})
Norns.Realms.default_realm!(tenant.id)
{:ok, _} = Norns.Realms.create_realm(tenant.id, %{name: "GoodHype"})

{:ok, fulla_box} = Norns.Gards.create_gard(%{tenant_id: tenant.id, name: "fulla-box"})
{:ok, _} = Norns.Gards.create_gard(%{tenant_id: tenant.id, name: "bubbo-sandbox-1", realms: "all"})
{:ok, gh_box} = Norns.Gards.create_gard(%{tenant_id: tenant.id, name: "goodhype-box", realms: ["goodhype"]})

{:ok, _} =
  Norns.Workers.ServerlessWorkers.create_serverless_worker(%{
    "tenant_id" => tenant.id,
    "worker_id" => "goodhype-scraper",
    "wake_url" => "https://example.com/wake",
    "tools" => [%{"name" => "fetch_tweets", "description" => "Fetch tweets", "input_schema" => %{}}],
    "capabilities" => ["tools"],
    "realms" => ["goodhype"]
  })

File.write!("/tmp/gards.json", Jason.encode!(%{fulla_box: [fulla_box.id, fulla_box.claim_token], gh_box: [gh_box.id, gh_box.claim_token]}))
