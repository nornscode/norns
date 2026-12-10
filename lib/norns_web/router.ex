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

    live "/", AgentsLive
    live "/agents/:id", AgentLive
    live "/agents/:agent/runs/:id", RunLive
    live "/runs", RunsLive
    live "/runs/:id", RunLive
    live "/tools", ToolsLive
    live "/workers", WorkersLive
    live "/gards", GardsLive
    live "/realms", RealmsLive
    live "/realms/:id", RealmLive
    live "/costs", CostsLive
    live "/costs/:agent_id", CostsLive
    post "/sign-out", SignOutController, :create
  end

  pipeline :api_public do
    plug :accepts, ["json"]
  end

  scope "/api/v1", NornsWeb do
    pipe_through :api_public

    # Webhook ingress — the token in the path is the credential; provider
    # signature verification happens in the controller against the raw body.
    post "/hooks/:token", HookIngestController, :create
  end

  scope "/api/v1", NornsWeb do
    pipe_through :api

    resources "/agents", AgentController, only: [:create, :index, :show, :update, :delete] do
      post "/messages", AgentController, :send_message
      get "/status", AgentController, :status
      get "/runs", AgentController, :runs
      get "/conversations", ConversationController, :index
      get "/conversations/:key", ConversationController, :show
      delete "/conversations/:key", ConversationController, :delete
    end

    get "/tools", ToolController, :index
    get "/tools/health", ToolController, :health

    # The realms this key can see. Creating and deleting them is admin.
    get "/realms", RealmController, :index

    # A realm's agents declared in one definition, pushed whole; each change
    # is a numbered version. Pushing to a slug that doesn't exist creates the
    # realm, for a key over every realm.
    put "/realms/:realm/definition", RealmController, :put_definition
    get "/realms/:realm/definition", RealmController, :show_definition
    get "/realms/:realm/versions", RealmController, :versions

    # Outbound: run state changes POSTed to a URL. Distinct from /hooks,
    # which is inbound.
    resources "/run_webhooks", RunWebhookController, only: [:create, :index, :show, :update, :delete] do
      post "/test", RunWebhookController, :test
    end

    resources "/triggers", TriggerController, only: [:create, :index, :show, :update, :delete] do
      post "/fire", TriggerController, :fire
    end

    # Inbound events: a name and a payload, fanned out to the tenant's event
    # triggers. Authenticated like the rest; a public, per-token door for
    # third-party services is /hooks.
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
    post "/runs/:id/retry", RunController, :retry
    post "/runs/:id/reply", RunController, :reply
    post "/runs/:id/cancel", RunController, :cancel
    post "/runs/:id/fork", RunController, :fork
  end

  pipeline :api_admin do
    plug NornsWeb.Plugs.RequireAllRealms
  end

  # Tenant-wide administration: a key over every realm only.
  scope "/api/v1", NornsWeb do
    pipe_through [:api, :api_admin]

    post "/realms", RealmController, :create
    delete "/realms/:id", RealmController, :delete

    # Every key of the tenant: api keys (all realms or some) and worker keys
    # (one gard). Listed and revoked by name.
    resources "/api_keys", ApiKeyController, only: [:create, :index, :delete], param: "name"

    get "/workers", WorkerController, :index

    resources "/serverless_workers", ServerlessWorkerController, only: [:create, :index, :show, :update, :delete] do
      post "/wake", ServerlessWorkerController, :wake
    end

    resources "/gards", GardController, only: [:create, :index, :show, :update, :delete] do
      get "/ports", GardController, :ports
    end
  end
end
