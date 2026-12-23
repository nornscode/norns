defmodule NornsWeb.Router do
  use NornsWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {NornsWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug NornsWeb.Plugs.SessionAuth
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug NornsWeb.Plugs.Auth
  end

  scope "/", NornsWeb do
    pipe_through :browser

    # NornsWeb.DashboardHooks lets an embedding app add on_mount hooks
    # (config :norns, :dashboard_on_mount).
    live_session :dashboard, on_mount: NornsWeb.DashboardHooks do
      live "/", AgentsLive
      live "/agents/:agent", AgentLive
      live "/goals", GoalsLive
      live "/events", EventsLive
      live "/agents/:agent/goals/:id", GoalLive
      live "/subagents", SubagentsLive
      live "/subagents/:id", SubagentLive
      live "/subagents/:subagent/runs/:id", RunLive
      live "/runs", RunsLive
      live "/runs/:id", RunLive
      live "/tools", ToolsLive, :index
      live "/tools/packs/:pack", ToolsLive, :pack
      live "/tools/:name", ToolsLive, :tool
      live "/workers", WorkersLive
      live "/gards", GardsLive
      live "/connections", ConnectionsLive, :index
      live "/connections/:id", ConnectionsLive, :show
      live "/credentials", CredentialsLive
      live "/keys", KeysLive
      live "/costs", CostsLive
      live "/costs/:subagent_id", CostsLive
    end

    post "/sign-out", SignOutController, :create
  end

  # A goal's public page: anyone with the link, no session auth. The token
  # in the path is the credential (Norns.Goals.get_public_goal/1).
  pipeline :public_browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {NornsWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  scope "/g", NornsWeb do
    pipe_through :public_browser

    live "/:token", PublicGoalLive
    live "/:token/runs/:id", PublicGoalLive
  end

  # MCP (Streamable HTTP): POST JSON-RPC here with a bearer api key. Each
  # tool is an /api/v2 action under the key's scope; see NornsWeb.MCP.
  forward "/mcp", NornsWeb.MCP

  # Personal sign-in pages (Norns.OAuth): public, the short link is the
  # credential. No session, no dashboard auth.
  pipeline :public_html do
    plug :accepts, ["html"]
    plug :put_secure_browser_headers
  end

  scope "/", NornsWeb do
    pipe_through :public_html

    get "/s/:code", OAuthController, :start
    get "/s/:code/go", OAuthController, :go
    get "/oauth/callback", OAuthController, :callback
  end

  pipeline :api_public do
    plug :accepts, ["json"]
  end

  # The credential gateway: the stand-in on the request is the credential
  # (Norns.Credentials). Anything a tool sends goes on to the named host.
  pipeline :gateway do
  end

  scope "/gateway", NornsWeb do
    pipe_through :gateway

    get "/_accounts", GatewayController, :accounts
    match :*, "/:host/*path", GatewayController, :forward
  end

  scope "/api/v2", NornsWeb do
    pipe_through :api_public

    # Webhook ingress — the token in the path is the credential; provider
    # signature verification happens in the controller against the raw body.
    post "/hooks/:token", HookIngestController, :create
  end

  scope "/api/v2", NornsWeb do
    pipe_through :api

    # The agents this key can see. Creating, changing, deleting and
    # restoring them takes a key over every agent, or a creator key over the
    # ones it made (the controller checks).
    get "/agents", AgentController, :index
    post "/agents", AgentController, :create
    get "/agents/:agent", AgentController, :show
    patch "/agents/:agent", AgentController, :update
    delete "/agents/:agent", AgentController, :delete
    post "/agents/:agent/restore", AgentController, :restore

    # An agent declared whole: its subagents and channels in one body. Each
    # change is a numbered version. Putting a slug that doesn't exist creates
    # the agent, for a key over every agent or a creator key.
    put "/agents/:agent", AgentController, :put_definition
    get "/agents/:agent/definition", AgentController, :show_definition
    get "/agents/:agent/versions", AgentController, :versions

    # Stop everything an Agent is doing and will do; resume delivers what
    # arrived meanwhile. GET .../spend is this hour's and today's spend
    # against its caps.
    post "/agents/:agent/pause", AgentController, :pause
    post "/agents/:agent/resume", AgentController, :resume
    get "/agents/:agent/spend", AgentController, :spend

    # Grants: which other Agents may ask this one (ask_agent), and at which
    # of its doors. A key that can see the Agent manages who may ask it.
    get "/agents/:agent/grants", AgentController, :grants
    post "/agents/:agent/grants", AgentController, :create_grant
    delete "/agents/:agent/grants/:id", AgentController, :revoke_grant

    # Run groups: a set of runs listed, capped and cancelled together
    # (Norns.Runs.Groups), for services built on Norns.
    get "/agents/:agent/groups", RunGroupController, :index
    post "/agents/:agent/groups", RunGroupController, :create
    get "/agents/:agent/groups/:id", RunGroupController, :show
    patch "/agents/:agent/groups/:id", RunGroupController, :update
    get "/agents/:agent/groups/:id/runs", RunGroupController, :runs
    post "/agents/:agent/groups/:id/close", RunGroupController, :close
    post "/agents/:agent/groups/:id/cancel", RunGroupController, :cancel

    # Goals: what a subagent works toward over many runs, its milestones,
    # status note and log (Norns.Goals).
    get "/agents/:agent/goals", GoalController, :index
    post "/agents/:agent/goals", GoalController, :create
    get "/agents/:agent/goals/:id", GoalController, :show
    patch "/agents/:agent/goals/:id", GoalController, :update
    get "/agents/:agent/goals/:id/entries", GoalController, :entries
    post "/agents/:agent/goals/:id/milestones/:milestone_id/decide", GoalController, :decide

    resources "/subagents", SubagentController, only: [:create, :index, :show, :update, :delete] do
      post "/messages", SubagentController, :send_message
      post "/restore", SubagentController, :restore
      get "/status", SubagentController, :status
      get "/runs", SubagentController, :runs
      get "/conversations", ConversationController, :index
      get "/conversations/:key", ConversationController, :show
      delete "/conversations/:key", ConversationController, :delete
    end

    get "/tools", ToolController, :index
    get "/tools/health", ToolController, :health

    # Outbound: run state changes POSTed to a URL. Distinct from /hooks,
    # which is inbound.
    resources "/run_webhooks", RunWebhookController, only: [:create, :index, :show, :update, :delete] do
      post "/test", RunWebhookController, :test
    end

    # Connections: messaging identities (a Slack workspace, a Telegram bot)
    # an Agent's channels route from. Secrets are write-only.
    get "/connectors", ConnectionController, :connectors

    resources "/connections", ConnectionController, only: [:create, :index, :show, :update, :delete] do
      get "/messages", ConnectionController, :messages
      post "/routes", ConnectionController, :create_route
      delete "/routes/:id", ConnectionController, :delete_route
    end

    # Personal sign-ins: OAuth apps people sign their own accounts in with,
    # and the grants they made. Client secrets are write-only.
    resources "/oauth/providers", OAuthProviderController, only: [:create, :index, :show, :update, :delete]
    get "/oauth/grants", OAuthProviderController, :grants
    delete "/oauth/grants/:id", OAuthProviderController, :revoke_grant
    # Credentials: secrets tools use through the gateway without seeing
    # them. The secret is write-only.
    # Stand-ins for a worker's work outside any run (a card's Send, a mail watch).
    post "/credentials/stand-ins", CredentialController, :stand_ins
    resources "/credentials", CredentialController, only: [:create, :index, :show, :update, :delete]

    resources "/triggers", TriggerController, only: [:create, :index, :show, :update, :delete] do
      post "/fire", TriggerController, :fire
    end

    # Inbound events: a name and a payload, fanned out to the account's event
    # triggers. Authenticated like the rest; a public, per-token door for
    # third-party services is /hooks.
    get "/events", EventController, :index
    post "/events", EventController, :create

    # Hook management. No collision with public ingest: ingest is POST
    # /hooks/:token, and nothing here answers POST on /hooks/:id.
    resources "/hooks", HookController, only: [:create, :index, :show, :update, :delete]

    get "/sessions", SessionController, :index
    get "/sessions/:id", SessionController, :show
    patch "/sessions/:id", SessionController, :update
    delete "/sessions/:id", SessionController, :delete
    post "/sessions/:id/restore", SessionController, :restore
    get "/runs", RunController, :index
    get "/runs/:id", RunController, :show
    get "/runs/:id/events", RunController, :events
    get "/runs/:id/summary", RunController, :summary
    get "/runs/:id/outcomes", RunController, :outcomes
    post "/runs/:id/outcomes", RunController, :record_outcome
    post "/runs/:id/retry", RunController, :retry
    post "/runs/:id/reply", RunController, :reply
    post "/runs/:id/cancel", RunController, :cancel
    post "/runs/:id/fork", RunController, :fork
  end

  # Creator keys an app made for its users: only a key with
  # mints_creator_keys, and only the keys it made.
  scope "/api/v2", NornsWeb do
    pipe_through :api

    resources "/creator_keys", CreatorKeyController, only: [:create, :index, :show, :update, :delete], param: "name"
    post "/creator_keys/:name/rotate", CreatorKeyController, :rotate
  end

  pipeline :api_admin do
    plug NornsWeb.Plugs.RequireAllAgents
  end

  # Account-wide administration: a key over every agent only.
  scope "/api/v2", NornsWeb do
    pipe_through [:api, :api_admin]

    # Every key of the account: api keys (all agents or some) and worker keys
    # (one gard). Listed and revoked by name.
    resources "/keys", ApiKeyController, only: [:create, :index, :delete], param: "name"
    post "/keys/:name/rotate", ApiKeyController, :rotate

    get "/workers", WorkerController, :index

    resources "/serverless_workers", ServerlessWorkerController, only: [:create, :index, :show, :update, :delete] do
      post "/wake", ServerlessWorkerController, :wake
    end

    resources "/gards", GardController, only: [:create, :index, :show, :update, :delete] do
      get "/ports", GardController, :ports
    end
  end
end
