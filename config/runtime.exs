import Config

# Private hosts that run webhooks and serverless worker wakes may call
# (Norns.Outbound), comma separated: a name, `.suffix`, or `*` for any.
if hosts = System.get_env("NORNS_PRIVATE_URL_HOSTS") do
  config :norns, :private_url_hosts, hosts |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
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
