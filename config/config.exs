import Config

config :norns,
  ecto_repos: [Norns.Repo]

config :norns, Norns.Repo,
  migration_timestamps: [type: :utc_datetime_usec]

config :norns, Oban,
  repo: Norns.Repo,
  plugins: [
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", Norns.Workers.TriggerScheduler},
       {"17 * * * *", Norns.Workers.RetentionJob}
     ]}
  ],
  queues: [default: 10]

config :norns,
  generators: [timestamp_type: :utc_datetime_usec]

config :norns, NornsWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [formats: [json: NornsWeb.ErrorJSON], layout: false],
  pubsub_server: Norns.PubSub,
  live_view: [signing_salt: "norns_lv_salt"]

config :tailwind,
  version: "4.1.12",
  norns: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

config :phoenix, :json_library, Jason

# Phoenix logs socket connect and channel join parameters at :info, and
# those carry API keys and gard claim tokens. Matches any key containing
# one of these terms (case sensitive), so "token" covers "claim_token".
config :phoenix, :filter_parameters, ["password", "token", "secret", "api_key"]

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

import_config "#{config_env()}.exs"
