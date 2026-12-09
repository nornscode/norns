import Config

# Public aggregate counts at GET /api/v1/public/stats (agents, runs). Off by
# default. NORNS_PUBLIC_STATS_ORIGINS is a comma-separated CORS allowlist;
# unset means any origin may read them.
if config_env() != :test do
  config :norns, :public_stats,
    enabled: System.get_env("NORNS_PUBLIC_STATS") in ["true", "1"],
    origins:
      (System.get_env("NORNS_PUBLIC_STATS_ORIGINS") || "*")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise "environment variable DATABASE_URL is missing"

  config :norns, Norns.Repo,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    socket_options: if(System.get_env("ECTO_IPV6") in ["true", "1"], do: [:inet6], else: [])

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise "environment variable SECRET_KEY_BASE is missing"

  phx_host = System.get_env("PHX_HOST") || "localhost"
  port = String.to_integer(System.get_env("PORT") || "4000")

  config :norns, NornsWeb.Endpoint,
    url: [host: phx_host, port: port, scheme: "http"],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: port],
    secret_key_base: secret_key_base,
    server: true
end
