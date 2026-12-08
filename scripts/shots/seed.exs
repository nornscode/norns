# Temporary: seeds demo cost data for PR screenshots.
alias Norns.{Repo, Runs}
alias Norns.Runs.RunEvent

{:ok, tenant} = Norns.Tenants.create_tenant(%{name: "Demo", slug: "demo", api_keys: %{"norns" => "shots-key"}})

agent = fn name ->
  {:ok, a} = Norns.Agents.create_agent(%{tenant_id: tenant.id, name: name, system_prompt: "x", status: "idle"})
  a
end

researcher = agent.("researcher")
searcher = agent.("web-searcher")
summarizer = agent.("summarizer")
triage = agent.("support-triage")
coach = agent.("goodhype-coach")

:rand.seed(:exsss, {1, 2, 3})
now = DateTime.utc_now()

mk_run = fn a, parent, at ->
  {:ok, r} =
    Runs.create_run(%{
      tenant_id: tenant.id,
      agent_id: a.id,
      trigger_type: "message",
      input: %{},
      status: "completed",
      parent_run_id: parent && parent.id,
      depth: if(parent, do: 1, else: 0)
    })

  r
end

calls = fn run, model, n, ctx, cache_ratio, out, at ->
  for i <- 1..n do
    input = round(ctx * (0.6 + 0.4 * i / n) * (0.8 + :rand.uniform() * 0.4))
    cache_read = round(input * cache_ratio)
    cache_write = if i == 1, do: round(input * 0.3), else: 0

    Repo.insert!(%RunEvent{
      tenant_id: tenant.id,
      run_id: run.id,
      sequence: i,
      event_type: "llm_response",
      source: "system",
      payload: %{
        "step" => i,
        "content" => "ok",
        "model" => model,
        "usage" => %{"input_tokens" => input, "output_tokens" => round(out * (0.5 + :rand.uniform())), "cache_read_tokens" => min(cache_read, input - cache_write), "cache_write_tokens" => cache_write}
      },
      inserted_at: DateTime.add(at, i * 5, :second)
    })
  end
end

for day <- 0..29 do
  at = DateTime.add(now, -day * 86_400 - 3600, :second)
  ramp = 1 + (29 - day) / 15

  for _ <- 1..round(2 * ramp) do
    r = mk_run.(researcher, nil, at)
    calls.(r, "claude-opus-5-5", 6, 40_000, 0.7, 1_500, at)
    s = mk_run.(searcher, r, at)
    calls.(s, "claude-sonnet-5-5", 10, 25_000, 0.5, 800, at)
    m = mk_run.(summarizer, r, at)
    calls.(m, "claude-haiku-5-5", 3, 60_000, 0.1, 2_000, at)
  end

  for _ <- 1..6 do
    t = mk_run.(triage, nil, at)
    calls.(t, "claude-haiku-5-5", 4, 8_000, 0.8, 300, at)
  end

  if rem(day, 2) == 0 do
    c = mk_run.(coach, nil, at)
    calls.(c, "claude-sonnet-5-5", 12, 90_000, 0.85, 1_200, at)
  end
end

IO.puts("RESEARCHER_ID=#{researcher.id}")
File.write!("/tmp/researcher_id", Integer.to_string(researcher.id))
