# Logs from passing tests are dropped; a failing test prints its own.
# `:open_defect` tests assert a reliability guarantee the code does not yet
# meet (docs/reliability.md); `:probe` tests are bounded measurements. Run
# either with `--only`. Baseline fault-injection probes (`:fault_probe`,
# docs/fault-injection.md) likewise.
ExUnit.start(capture_log: true, exclude: [:open_defect, :probe, :fault_probe])
Ecto.Adapters.SQL.Sandbox.mode(Norns.Repo, :manual)

# Serverless-worker wakes go to a Req.Test plug; give it a default that
# swallows strays (see Norns.WakeStub).
Norns.WakeStub.install_default()
Norns.RunWebhookStub.install_default()

# Define a simple test tool for use in process tests
test_tool = %Norns.TestWorker.Tool{
  name: "web_search",
  description: "Test web search",
  input_schema: %{},
  handler: fn %{"query" => query} ->
    {:ok, "Search results for '#{query}': stub result"}
  end
}

# Start the test worker — serves the llm and tools tasks core dispatches
{:ok, _pid} = Norns.TestWorker.start_link(tools: [test_tool])
