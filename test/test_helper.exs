ExUnit.start()

# The login history_query's pool uses (config/test.exs): a member of
# norns_history_reader, which the migration created and granted.
Ecto.Adapters.SQL.Sandbox.unboxed_run(Norns.Repo, fn ->
  Norns.Repo.query!("""
  DO $$
  BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'norns_history_test') THEN
      CREATE ROLE norns_history_test LOGIN PASSWORD 'norns_history_test' IN ROLE norns_history_reader;
    END IF;
  END
  $$
  """)
end)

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
