import Config

database_url =
  System.get_env("TEST_DATABASE_URL") ||
    "ecto://#{System.get_env("POSTGRES_USER", "norns")}:#{System.get_env("POSTGRES_PASSWORD", "norns")}@#{System.get_env("POSTGRES_HOST", "localhost")}/norns_test#{System.get_env("MIX_TEST_PARTITION")}"

config :norns, Norns.Repo,
  url: database_url,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :norns, Oban,
  repo: Norns.Repo,
  plugins: false,
  queues: false,
  testing: :inline

config :norns, NornsWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "test-only-secret-key-base-that-is-at-least-64-bytes-long-for-phoenix",
  server: false

# Wakes for serverless workers go to a Req.Test plug instead of the network,
# and the re-wake cooldown is short enough to observe in a test.
config :norns, :wake_req_options, plug: {Req.Test, Norns.Workers.Wake}
config :norns, :wake_cooldown_ms, 150
# Run webhook deliveries likewise (see Norns.RunWebhookStub).
config :norns, :run_webhook_req_options, plug: {Req.Test, Norns.Runs.RunWebhooks}
# Personal sign-in token and userinfo calls (see Norns.OAuthStub).
config :norns, :oauth_req_options, plug: Norns.OAuthStub
config :norns, :public_url, "https://norns.test"
config :norns, :gateway_req_options, plug: NornsWeb.GatewayStub
# A GitHub App credential's installation and token calls (same stub).
config :norns, :github_app_req_options, plug: NornsWeb.GatewayStub

config :logger, level: :warning

# Recovery of a dead subagent process (`Norns.Subagents.Recovery`): quick
# retries a test can wait out, and no periodic sweep across tests.
config :norns, Norns.Subagents.Recovery, backoff_ms: [0, 50, 100], window_ms: 60_000, sweep_ms: nil
