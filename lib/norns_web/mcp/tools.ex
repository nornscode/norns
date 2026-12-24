defmodule NornsWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers. Each one is a REST action of the API
  (`NornsWeb.Router`, `/api/v2`), so a tool sees and changes exactly what the
  same key could through REST: the controller does the scoping and the
  validation, and the tool only names it.

  A tool's `route` is `{controller, action, path_params}`: the arguments
  named in `path_params` become the action's path params (as strings, like a
  URL's), the rest its query or body params. `:get` tools stringify their
  arguments, as a query string would.

  Annotations follow MCP: `readOnlyHint` for reads; writes say whether they
  are `destructiveHint` (stops or removes something) and `idempotentHint`.
  """

  alias NornsWeb.{
    AgentController,
    ApiKeyController,
    ConnectionController,
    ConversationController,
    CredentialController,
    EventController,
    GoalController,
    HookController,
    RunController,
    SubagentController,
    ToolController,
    TriggerController,
    WorkerController
  }

  @goal_rollover %{
    type: "integer",
    description:
      "Default 30000: once the history a run would carry reaches this many estimated tokens, the run starts over from the goal and its note, keeping the last few messages. 0 never does."
  }

  @goal_metric %{
    type: "object",
    description: "Optional number to move: {name, unit, target, direction: up|down, kind, start, hold_days, period}. kind is the goal's shape: reach (get up to target), reduce (bring down to target), hold (reach target, then keep it hold_days days in a row), within (stay inside the target limit day after day), rate (target per period, week or month; each reading is the period's count so far); left out, it is hold with hold_days, reduce when direction is down, else reach. start: where it stood when the goal began; the chart counts from it and draws the pace line from it to the target by the deadline.",
    properties: %{
      name: %{type: "string"},
      unit: %{type: "string"},
      target: %{type: "number"},
      start: %{type: "number"},
      hold_days: %{type: "integer"},
      kind: %{type: "string", enum: ["reach", "reduce", "hold", "within", "rate"]},
      period: %{type: "string", enum: ["week", "month"]},
      direction: %{type: "string", enum: ["up", "down"]}
    }
  }

  @agent %{type: "string", description: "The Agent's slug (e.g. \"pls\") or id."}
  @run_id %{type: "integer", description: "The run's id."}
  @subagent_id %{type: "integer", description: "The subagent's id."}

  @workers %{
    type: "string",
    enum: ["own", "shared"],
    description:
      "Who serves its runs. shared: the account's shared workers (an Agent built here, with no worker of its own; the default on create here). own: only workers whose key or join names it."
  }

  @read %{readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false}

  defp write(opts) do
    %{
      readOnlyHint: false,
      destructiveHint: Keyword.get(opts, :destructive, false),
      idempotentHint: Keyword.get(opts, :idempotent, false),
      openWorldHint: false
    }
  end

  defp schema(props, required \\ []) do
    base = %{type: "object", properties: props, additionalProperties: false}
    if required == [], do: base, else: Map.put(base, :required, required)
  end

  @doc "Every tool, in the order `tools/list` gives them."
  def all do
    [
      # Agents
      %{
        name: "list_agents",
        title: "List Agents",
        description:
          "The Agents this key can see. An Agent (e.g. pls, GoodHype) is the product a person talks to; " <>
            "it owns subagents, front doors, keys and costs. Start here.",
        inputSchema: schema(%{archived: %{type: "boolean", description: "List archived Agents instead."}}),
        annotations: @read,
        method: :get,
        route: {AgentController, :index, []}
      },
      %{
        name: "get_agent",
        title: "Get Agent",
        description: "One Agent with its subagents (role, status, model).",
        inputSchema: schema(%{agent: @agent}, ["agent"]),
        annotations: @read,
        method: :get,
        route: {AgentController, :show, ["agent"]}
      },
      %{
        name: "get_agent_definition",
        title: "Get Agent definition",
        description:
          "The Agent's current declared definition: every subagent's system prompt, model, tools and channels, and its version.",
        inputSchema: schema(%{agent: @agent}, ["agent"]),
        annotations: @read,
        method: :get,
        route: {AgentController, :show_definition, ["agent"]}
      },
      %{
        name: "get_agent_spend",
        title: "Get Agent spend",
        description: "The Agent's spend this hour and today, against its caps, and whether it is paused.",
        inputSchema: schema(%{agent: @agent}, ["agent"]),
        annotations: @read,
        method: :get,
        route: {AgentController, :spend, ["agent"]}
      },
      %{
        name: "pause_agent",
        title: "Pause Agent",
        description:
          "Stop everything the Agent is doing: in-flight runs are cancelled and new messages are held until resume_agent.",
        inputSchema: schema(%{agent: @agent}, ["agent"]),
        annotations: write(destructive: true, idempotent: true),
        method: :post,
        route: {AgentController, :pause, ["agent"]}
      },
      %{
        name: "resume_agent",
        title: "Resume Agent",
        description: "Resume a paused Agent; messages held while it was paused are delivered.",
        inputSchema: schema(%{agent: @agent}, ["agent"]),
        annotations: write(idempotent: true),
        method: :post,
        route: {AgentController, :resume, ["agent"]}
      },
      %{
        name: "push_agent_definition",
        title: "Push Agent definition",
        description:
          "Replace the Agent's definition with `subagents` (and `channels`), as a new numbered version. " <>
            "Subagents left out are archived. Read get_agent_definition first and send it back changed. " <>
            "If the Agent's definition_owner is code, the app that pushes it at boot will overwrite this on its next deploy; " <>
            "set definition_owner to norns with update_agent to keep edits made here.",
        inputSchema:
          schema(
            %{
              agent: @agent,
              subagents: %{type: "array", items: %{type: "object"}, description: "Every subagent, as get_agent_definition returns them."},
              channels: %{type: "array", items: %{type: "object"}, description: "The Agent's channels, if it has any."}
            },
            ["agent", "subagents"]
          ),
        annotations: write(destructive: true, idempotent: true),
        method: :put,
        route: {AgentController, :put_definition, ["agent"]},
        force: %{"source" => "norns"}
      },

      # Subagents
      %{
        name: "list_subagents",
        title: "List subagents",
        description: "Subagents (the units that run: a prompt, a model, tools), across the key's Agents or in one.",
        inputSchema: schema(%{agent: Map.put(@agent, :description, "Only this Agent's subagents (slug or id).")}),
        annotations: @read,
        method: :get,
        route: {SubagentController, :index, []}
      },
      %{
        name: "get_subagent",
        title: "Get subagent",
        description: "One subagent: system prompt, model, tool policy, status.",
        inputSchema: schema(%{subagent_id: @subagent_id}, ["subagent_id"]),
        annotations: @read,
        method: :get,
        route: {SubagentController, :show, [{"subagent_id", "id"}]}
      },
      %{
        name: "get_subagent_status",
        title: "Get subagent status",
        description: "The subagent's live process state (idle, awaiting_llm, awaiting_tools, waiting) and current run.",
        inputSchema: schema(%{subagent_id: @subagent_id}, ["subagent_id"]),
        annotations: @read,
        method: :get,
        route: {SubagentController, :status, ["subagent_id"]}
      },
      %{
        name: "send_message",
        title: "Send message",
        description:
          "Send a message to a subagent. Starts a run (or joins the conversation's current one, per its input policy) " <>
            "and returns at once with the run id; follow it with get_run.",
        inputSchema:
          schema(
            %{
              subagent_id: @subagent_id,
              content: %{type: "string", description: "The message."},
              conversation_key: %{type: "string", description: "Continue this conversation; left out, a new one starts."}
            },
            ["subagent_id", "content"]
          ),
        annotations: write([]),
        method: :post,
        route: {SubagentController, :send_message, ["subagent_id"]},
        defaults: %{"source" => "mcp"}
      },
      %{
        name: "archive_subagent",
        title: "Archive subagent",
        description:
          "Archive a subagent: it stops taking messages and leaves the lists. Refused while it has runs under way unless force is true, which cancels them. restore_subagent undoes it.",
        inputSchema: schema(%{subagent_id: @subagent_id, force: %{type: "boolean"}}, ["subagent_id"]),
        annotations: write(destructive: true, idempotent: true),
        method: :delete,
        route: {SubagentController, :delete, [{"subagent_id", "id"}]}
      },
      %{
        name: "restore_subagent",
        title: "Restore subagent",
        description: "Bring an archived subagent back.",
        inputSchema: schema(%{subagent_id: @subagent_id}, ["subagent_id"]),
        annotations: write(idempotent: true),
        method: :post,
        route: {SubagentController, :restore, ["subagent_id"]}
      },
      %{
        name: "list_conversations",
        title: "List conversations",
        description: "A subagent's conversations, by key.",
        inputSchema: schema(%{subagent_id: @subagent_id}, ["subagent_id"]),
        annotations: @read,
        method: :get,
        route: {ConversationController, :index, ["subagent_id"]}
      },
      %{
        name: "get_conversation",
        title: "Get conversation",
        description: "One conversation of a subagent, with its messages.",
        inputSchema: schema(%{subagent_id: @subagent_id, key: %{type: "string", description: "The conversation key."}}, ["subagent_id", "key"]),
        annotations: @read,
        method: :get,
        route: {ConversationController, :show, ["subagent_id", "key"]}
      },

      # Runs
      %{
        name: "list_runs",
        title: "List runs",
        description: "Recent runs, newest first, optionally narrowed.",
        inputSchema:
          schema(%{
            agent: Map.put(@agent, :description, "Only this Agent's runs (slug or id)."),
            subagent_id: Map.put(@subagent_id, :description, "Only this subagent's runs."),
            status: %{type: "string", enum: ["pending", "running", "waiting", "completed", "failed", "superseded"]},
            outcome: %{type: "string", description: "A label (e.g. good), any (has an outcome) or none."},
            limit: %{type: "integer", minimum: 1, maximum: 200, description: "Default 50."}
          }),
        annotations: @read,
        method: :get,
        route: {RunController, :index, []}
      },
      %{
        name: "get_run",
        title: "Get run",
        description: "One run: status, input, output, error, cost, model, caller, parent, and what it waits on.",
        inputSchema: schema(%{run_id: @run_id}, ["run_id"]),
        annotations: @read,
        method: :get,
        route: {RunController, :show, [{"run_id", "id"}]}
      },
      %{
        name: "get_run_summary",
        title: "Get run summary",
        description:
          "A fixed-size account of what the run did (steps, tool calls, errors). Use this before get_run_events: " <>
            "it stays a few kilobytes however long the run was, and names the event ranges it elides.",
        inputSchema: schema(%{run_id: @run_id}, ["run_id"]),
        annotations: @read,
        method: :get,
        route: {RunController, :summary, [{"run_id", "id"}]}
      },
      %{
        name: "get_run_events",
        title: "Get run events",
        description: "The run's event log, a slice at a time. Events carry full message arrays, so prefer get_run_summary and fetch ranges it names.",
        inputSchema:
          schema(
            %{
              run_id: @run_id,
              from_seq: %{type: "integer", minimum: 0, description: "First sequence number to return. Default 0."},
              limit: %{type: "integer", minimum: 1, maximum: 200, description: "Most events to return. Default 50."}
            },
            ["run_id"]
          ),
        annotations: @read,
        method: :get,
        route: {RunController, :events, [{"run_id", "id"}]},
        slice: true
      },
      %{
        name: "reply_to_run",
        title: "Reply to run",
        description: "Answer a run that is waiting on a person (its ask_human question). Pass the question's question_id (get_run's waiting_for): it may be left out only while the run has asked one question.",
        inputSchema:
          schema(
            %{
              run_id: @run_id,
              answer: %{type: "string"},
              question_id: %{type: "string", description: "The question being answered: the run's waiting_for.question_id. Required once the run has asked more than one question; refused if another question is open."},
              tool_call_id: %{type: "string", description: "The question by its worker id (waiting_for.tool_call_id). Prefer question_id: refused when the run reused this id for more than one question."}
            },
            ["run_id", "answer"]
          ),
        annotations: write([]),
        method: :post,
        route: {RunController, :reply, [{"run_id", "id"}]}
      },
      %{
        name: "record_outcome",
        title: "Record outcome",
        description: "Record how a run turned out: a short label (good, bad, ...), optionally a score (higher is better) and a note.",
        inputSchema:
          schema(
            %{
              run_id: @run_id,
              label: %{type: "string", maxLength: 64},
              score: %{type: "number"},
              text: %{type: "string", description: "A note, searchable by the Agent's history tools."},
              key: %{type: "string", description: "An outcome with a key the run already has is not recorded twice."}
            },
            ["run_id", "label"]
          ),
        annotations: write([]),
        method: :post,
        route: {RunController, :record_outcome, [{"run_id", "id"}]}
      },
      %{
        name: "retry_run",
        title: "Retry run",
        description: "Start a new run with a failed run's input.",
        inputSchema: schema(%{run_id: @run_id}, ["run_id"]),
        annotations: write([]),
        method: :post,
        route: {RunController, :retry, [{"run_id", "id"}]}
      },
      %{
        name: "fork_run",
        title: "Fork run",
        description:
          "Replay a run from a step in a fresh conversation, optionally with a new message, system prompt or model " <>
            "(a prompt or model change makes a variant subagent). For trying a prompt change against a real run.",
        inputSchema:
          schema(
            %{
              run_id: @run_id,
              step: %{type: "integer", description: "Fork from the history as it stood after this LLM step."},
              message: %{type: "string"},
              system_prompt: %{type: "string"},
              model: %{type: "string"}
            },
            ["run_id", "step"]
          ),
        annotations: write([]),
        method: :post,
        route: {RunController, :fork, [{"run_id", "id"}]}
      },
      %{
        name: "cancel_run",
        title: "Cancel run",
        description: "Stop a run under way. It fails with error cancelled; the conversation stays and takes the next message.",
        inputSchema: schema(%{run_id: @run_id}, ["run_id"]),
        annotations: write(destructive: true, idempotent: true),
        method: :post,
        route: {RunController, :cancel, [{"run_id", "id"}]}
      },
      %{
        name: "list_run_outcomes",
        title: "List run outcomes",
        description: "A run's recorded outcomes, oldest first.",
        inputSchema: schema(%{run_id: @run_id}, ["run_id"]),
        annotations: @read,
        method: :get,
        route: {RunController, :outcomes, [{"run_id", "id"}]}
      },

      # Triggers and tools
      %{
        name: "list_triggers",
        title: "List triggers",
        description: "Cron, one-time and event triggers that start runs.",
        inputSchema: schema(%{subagent_id: Map.put(@subagent_id, :description, "Only this subagent's triggers.")}),
        annotations: @read,
        method: :get,
        route: {TriggerController, :index, []}
      },
      %{
        name: "fire_trigger",
        title: "Fire trigger",
        description: "Fire a trigger now, outside its schedule.",
        inputSchema: schema(%{trigger_id: %{type: "integer"}}, ["trigger_id"]),
        annotations: write([]),
        method: :post,
        route: {TriggerController, :fire, ["trigger_id"]}
      },
      %{
        name: "list_events",
        title: "List events",
        description:
          "The latest events on the account's event bus, newest first: name, payload, who published it (an Agent's publish, Norns, or the API) and each delivery to an event trigger (delivered with its run, or waiting for a busy subagent).",
        inputSchema:
          schema(%{
            event: %{type: "string", description: "Only events with this name."},
            limit: %{type: "integer", minimum: 1, maximum: 200, description: "Default 50."}
          }),
        annotations: @read,
        method: :get,
        route: {EventController, :index, []}
      },
      %{
        name: "publish_event",
        title: "Publish event",
        description:
          "Publish a named event with a JSON payload to the account's event triggers subscribed to it. Each starts a run, or waits if its subagent is busy.",
        inputSchema:
          schema(
            %{
              event: %{type: "string", description: "Lowercase letters, digits and _ . : -, e.g. deploy.finished"},
              payload: %{type: "object"}
            },
            ["event"]
          ),
        annotations: write([]),
        method: :post,
        route: {EventController, :create, []}
      },
      %{
        name: "list_tools",
        title: "List tools",
        description: "Tools the connected workers offer, and the built-ins.",
        inputSchema: schema(%{}),
        annotations: @read,
        method: :get,
        route: {ToolController, :index, []}
      },
      %{
        name: "get_tool_health",
        title: "Get tool health",
        description: "Per tool: calls, errors and latency over recent days.",
        inputSchema: schema(%{days: %{type: "integer", minimum: 1, maximum: 90, description: "Default 7."}}),
        annotations: @read,
        method: :get,
        route: {ToolController, :health, []}
      }
    ] ++ build_tools()
  end

  @match %{
    type: "object",
    description:
      "Which messages: dm (true/false), mention (true: mentioned, or a DM), chats (ids or names like #eng), senders (ids). Empty: every message.",
    properties: %{
      dm: %{type: "boolean"},
      mention: %{type: "boolean"},
      chats: %{type: "array", items: %{type: "string"}},
      senders: %{type: "array", items: %{type: "string"}}
    }
  }

  @conversation %{
    type: "string",
    enum: ["thread", "chat", "sender"],
    description: "How messages group into conversations. Default thread."
  }

  # Building and wiring: creating Agents, connections, routes, grants,
  # triggers, hooks and keys. Secrets never pass through MCP: a connection's
  # tokens and a credential's secret are pasted on the dashboard page the
  # result links to.
  defp build_tools do
    [
      %{
        name: "create_agent",
        title: "Create Agent",
        description:
          "Create an empty Agent. Then push_agent_definition to give it subagents and channels. Needs a key over every Agent, or a creator key.",
        inputSchema:
          schema(
            %{
              name: %{type: "string", description: "Display name, e.g. Support Bot."},
              slug: %{type: "string", description: "URL name; derived from the name if left out."},
              workers: @workers
            },
            ["name"]
          ),
        annotations: write([]),
        method: :post,
        route: {AgentController, :create, []},
        # Built here, it has no worker of its own: the account's shared
        # workers serve it unless the caller says otherwise.
        defaults: %{"workers" => "shared", "definition_owner" => "norns"},
        admin: true,
        creator: true
      },
      %{
        name: "update_agent",
        title: "Update Agent",
        description:
          "Rename an Agent, set who serves its runs (workers: own or shared), or where its definition is edited " <>
            "(definition_owner: code, pushed by an app at boot, or norns, edited here; an app's push to a norns one is skipped), " <>
            "or which credentials hold its own model keys (model_keys: provider to credential name, so its model calls bill its key, not Norns's). " <>
            "Needs a key over every Agent, or the creator key that made it.",
        inputSchema:
          schema(
            %{
              agent: @agent,
              name: %{type: "string", description: "New display name."},
              slug: %{type: "string", description: "New URL name."},
              workers: @workers,
              definition_owner: %{type: "string", enum: ["code", "norns"], description: "Where the definition is edited."},
              model_keys: %{
                type: "object",
                additionalProperties: %{type: ["string", "null"]},
                description:
                  "Bring your own key: provider (anthropic, openai, openrouter, xai, deepseek, mistral) to the name of a credential " <>
                    "holding the Agent's API key for it; null removes one. The key itself is pasted on the Agent's dashboard page, never here."
              }
            },
            ["agent"]
          ),
        annotations: write([]),
        method: :patch,
        route: {AgentController, :update, ["agent"]},
        admin: true,
        creator: true
      },
      %{
        name: "list_connectors",
        title: "List connectors",
        description:
          "Messaging connectors a connection can use (slack, telegram, sms, ...), with the secrets and config each needs, and which ones Norns can host itself (no gateway worker needed).",
        inputSchema: schema(%{}),
        annotations: @read,
        method: :get,
        route: {ConnectionController, :connectors, []}
      },
      %{
        name: "list_connections",
        title: "List connections",
        description: "Messaging connections (a Slack workspace, a Telegram bot) and whether a gateway is listening on each.",
        inputSchema: schema(%{}),
        annotations: @read,
        method: :get,
        route: {ConnectionController, :index, []}
      },
      %{
        name: "get_connection",
        title: "Get connection",
        description: "One connection: status, which secrets are set, and the Agents' channels and routes bound to it.",
        inputSchema: schema(%{connection_id: %{type: "integer"}}, ["connection_id"]),
        annotations: @read,
        method: :get,
        route: {ConnectionController, :show, [{"connection_id", "id"}]}
      },
      %{
        name: "create_connection",
        title: "Create connection",
        description:
          "Create a messaging connection. Its secrets (bot tokens) are not taken here: the result's set_secrets_at is the dashboard page where the person pastes them. " <>
            "Then route messages to a subagent with create_route (or a channel in the Agent definition).",
        inputSchema:
          schema(
            %{
              name: %{type: "string", description: "Unique in the account, e.g. acme-slack."},
              connector: %{type: "string", description: "From list_connectors, e.g. slack."},
              agent: Map.put(@agent, :description, "Keep the connection to this Agent. Left out: any Agent may bind it."),
              config: %{type: "object", description: "Non-secret settings the connector lists under config."},
              hosted: %{type: "boolean", description: "Let Norns hold it itself (only connectors list_connectors marks hosted)."}
            },
            ["name", "connector"]
          ),
        annotations: write([]),
        method: :post,
        route: {ConnectionController, :create, []},
        force: %{"secrets" => nil},
        link: :connection
      },
      %{
        name: "update_connection",
        title: "Update connection",
        description: "Rename a connection, change its config, enable or disable it, or change which Agent may use it.",
        inputSchema:
          schema(
            %{
              connection_id: %{type: "integer"},
              name: %{type: "string"},
              config: %{type: "object"},
              enabled: %{type: "boolean"},
              agent: Map.put(@agent, :description, "Agent that may use it; empty string opens it to every Agent.")
            },
            ["connection_id"]
          ),
        annotations: write(idempotent: true),
        method: :patch,
        route: {ConnectionController, :update, [{"connection_id", "id"}]},
        force: %{"secrets" => nil}
      },
      %{
        name: "delete_connection",
        title: "Delete connection",
        description: "Delete a connection and its secrets. Every channel and route on it stops receiving messages.",
        inputSchema: schema(%{connection_id: %{type: "integer"}}, ["connection_id"]),
        annotations: write(destructive: true, idempotent: true),
        method: :delete,
        route: {ConnectionController, :delete, [{"connection_id", "id"}]}
      },
      %{
        name: "create_route",
        title: "Create route",
        description:
          "Send a connection's messages to a subagent, without a definition push: e.g. Slack mentions and DMs to support-agent.",
        inputSchema:
          schema(
            %{
              connection_id: %{type: "integer"},
              agent: @agent,
              subagent: %{type: "string", description: "Name of a live subagent of that Agent."},
              match: @match,
              conversation: @conversation
            },
            ["connection_id", "agent", "subagent"]
          ),
        annotations: write([]),
        method: :post,
        route: {ConnectionController, :create_route, ["connection_id"]}
      },
      %{
        name: "delete_route",
        title: "Delete route",
        description: "Remove a route (get_connection lists them): its messages stop reaching that subagent.",
        inputSchema: schema(%{connection_id: %{type: "integer"}, route_id: %{type: "integer"}}, ["connection_id", "route_id"]),
        annotations: write(destructive: true, idempotent: true),
        method: :delete,
        route: {ConnectionController, :delete_route, ["connection_id", {"route_id", "id"}]}
      },
      %{
        name: "list_grants",
        title: "List grants",
        description: "Who may ask this Agent (incoming), whom it may ask (outgoing), and its doors (what can be granted).",
        inputSchema: schema(%{agent: @agent}, ["agent"]),
        annotations: @read,
        method: :get,
        route: {AgentController, :grants, ["agent"]}
      },
      %{
        name: "create_grant",
        title: "Create grant",
        description: "Let another Agent ask this one through one of its doors.",
        inputSchema:
          schema(
            %{
              agent: Map.put(@agent, :description, "The Agent being asked (slug or id)."),
              from: %{type: "string", description: "Slug of the Agent that may ask."},
              door: %{type: "string", description: "One of this Agent's doors (list_grants)."},
              expires_at: %{type: "string", description: "ISO 8601; left out, it does not expire."}
            },
            ["agent", "from", "door"]
          ),
        annotations: write([]),
        method: :post,
        route: {AgentController, :create_grant, ["agent"]}
      },
      %{
        name: "revoke_grant",
        title: "Revoke grant",
        description: "Stop another Agent asking this one.",
        inputSchema: schema(%{agent: @agent, grant_id: %{type: "integer"}}, ["agent", "grant_id"]),
        annotations: write(destructive: true, idempotent: true),
        method: :delete,
        route: {AgentController, :revoke_grant, ["agent", {"grant_id", "id"}]}
      },
      # Goals
      %{
        name: "list_goals",
        title: "List goals",
        description:
          "The Agent's goals: what each subagent is working toward over many runs, with milestones, status note, metric and deadline.",
        inputSchema:
          schema(
            %{
              agent: @agent,
              status: %{type: "string", description: "active, paused, done, abandoned or missed; comma-separated for several."}
            },
            ["agent"]
          ),
        annotations: @read,
        method: :get,
        route: {GoalController, :index, ["agent"]}
      },
      %{
        name: "get_goal",
        title: "Get goal",
        description: "One goal in full: milestones, status note, metric readings, spend against its budget, runs, and its latest changes.",
        inputSchema: schema(%{agent: @agent, goal_id: %{type: "integer"}}, ["agent", "goal_id"]),
        annotations: @read,
        method: :get,
        route: {GoalController, :show, ["agent", {"goal_id", "id"}]}
      },
      %{
        name: "get_goal_entries",
        title: "Get goal log",
        description: "A goal's log, newest first: notes, metric readings, milestones done or changed, status changes, each with the run that made it.",
        inputSchema:
          schema(
            %{
              agent: @agent,
              goal_id: %{type: "integer"},
              kind: %{type: "string", description: "created, note, metric, milestone, status or edit; comma-separated for several."},
              limit: %{type: "integer"},
              before_id: %{type: "integer"}
            },
            ["agent", "goal_id"]
          ),
        annotations: @read,
        method: :get,
        route: {GoalController, :entries, ["agent", {"goal_id", "id"}]}
      },
      %{
        name: "create_goal",
        title: "Create goal",
        description:
          "Give a subagent a goal to work toward over days or weeks. While it is active, every run of that subagent carries it, " <>
            "and the subagent can update its status note, record the metric and complete milestones. One open goal per subagent.",
        inputSchema:
          schema(
            %{
              agent: @agent,
              subagent: %{type: "string", description: "The subagent that works on it, by name or id."},
              title: %{type: "string"},
              target: %{type: "string", description: "What done looks like, in a sentence or two."},
              done_when: %{type: "array", items: %{type: "string"}, description: "Checks that must all hold for the goal to be done."},
              metric: @goal_metric,
              deadline: %{type: "string", description: "ISO 8601."},
              budget_usd: %{type: "number", description: "Total LLM spend allowed for the goal; over it, the goal pauses."},
              fresh_runs: %{type: "boolean", description: "Default true: each scheduled or event run starts a new conversation, carrying only the goal and its note."},
              rollover_at: @goal_rollover,
              checker: %{type: "string", description: "A subagent of the same Agent that judges each milestone before it counts."},
              review_cron: %{type: "string", description: "When the subagent reviews the goal, e.g. \"0 9 * * 1\" for Mondays at 9."},
              review_timezone: %{type: "string", description: "IANA time zone for review_cron. Default UTC."},
              status_note: %{type: "string", description: "A starting note."},
              milestones: %{
                type: "array",
                description: "The plan: [{title, check, due_at}].",
                items: %{
                  type: "object",
                  properties: %{title: %{type: "string"}, check: %{type: "string"}, due_at: %{type: "string"}, needs_approval: %{type: "boolean"}},
                  required: ["title"]
                }
              }
            },
            ["agent", "subagent", "title", "target"]
          ),
        annotations: write([]),
        method: :post,
        route: {GoalController, :create, ["agent"]}
      },
      %{
        name: "update_goal",
        title: "Update goal",
        description:
          "Change a goal: its fields, its status (paused, active, abandoned, done), its deadline or budget, or its plan " <>
            "(add_milestones, drop_milestones by id).",
        inputSchema:
          schema(
            %{
              agent: @agent,
              goal_id: %{type: "integer"},
              title: %{type: "string"},
              target: %{type: "string"},
              done_when: %{type: "array", items: %{type: "string"}},
              metric: Map.put(@goal_metric, :description, @goal_metric.description <> " A new name, unit or direction starts a fresh series; a new target keeps the readings."),
              deadline: %{type: "string"},
              budget_usd: %{type: "number"},
              fresh_runs: %{type: "boolean"},
              rollover_at: @goal_rollover,
              checker: %{type: "string", description: "Subagent name or id; empty string removes it."},
              public: %{type: "boolean", description: "Turn the goal's public read-only page on or off. Its link is public_path."},
              public_tools: %{type: "array", items: %{type: "string"}, description: "Tools whose arguments and results the public page shows."},
              review_cron: %{type: "string"},
              review_timezone: %{type: "string"},
              status: %{type: "string", enum: ["active", "paused", "done", "abandoned"]},
              status_note: %{type: "string"},
              add_milestones: %{
                type: "array",
                items: %{
                  type: "object",
                  properties: %{title: %{type: "string"}, check: %{type: "string"}, due_at: %{type: "string"}},
                  required: ["title"]
                }
              },
              drop_milestones: %{type: "array", items: %{type: "integer"}}
            },
            ["agent", "goal_id"]
          ),
        annotations: write([]),
        method: :patch,
        route: {GoalController, :update, ["agent", {"goal_id", "id"}]}
      },
      %{
        name: "decide_milestone",
        title: "Approve milestone",
        description: "Approve a goal's milestone that is awaiting a person's approval, or send it back with a note (it is pending again).",
        inputSchema:
          schema(
            %{
              agent: @agent,
              goal_id: %{type: "integer"},
              milestone_id: %{type: "integer"},
              approve: %{type: "boolean"},
              note: %{type: "string"}
            },
            ["agent", "goal_id", "milestone_id", "approve"]
          ),
        annotations: write([]),
        method: :post,
        route: {GoalController, :decide, ["agent", {"goal_id", "id"}, "milestone_id"]}
      },
      %{
        name: "list_credentials",
        title: "List credentials",
        description:
          "Secrets tools use through the gateway without seeing them, and the hosts each may go to. New ones are added on the dashboard's credentials page, so the secret never passes through here.",
        inputSchema: schema(%{}),
        annotations: @read,
        method: :get,
        route: {CredentialController, :index, []},
        link: :credentials
      },
      %{
        name: "create_trigger",
        title: "Create trigger",
        description:
          "Start runs on a subagent without a person: kind schedule (cron in a time zone), once (at fire_at) or event (named event posted to /api/v2/events).",
        inputSchema:
          schema(
            %{
              subagent_id: @subagent_id,
              name: %{type: "string"},
              kind: %{type: "string", enum: ["schedule", "once", "event"], description: "Default schedule."},
              cron: %{type: "string", description: "Five-field cron, e.g. \"30 7 * * 1-5\"."},
              timezone: %{type: "string", description: "IANA zone, e.g. America/Toronto. Default Etc/UTC."},
              fire_at: %{type: "string", description: "ISO 8601, for kind once."},
              event: %{type: "string", description: "Event name, for kind event."},
              event_filter: %{type: "object", description: "Top-level payload keys that must match."},
              message: %{type: "string", description: "What the run starts with, as if a person sent it."},
              conversation_key: %{type: "string", description: "Share history across firings; left out, each firing starts fresh."},
              post_to: %{
                type: "object",
                description: "Post each run's answer to a chat: {connection: id or name, chat: chat id, e.g. a Slack channel id}. The connection must be kept to this subagent's Agent or open to every Agent.",
                properties: %{connection: %{type: "string"}, chat: %{type: "string"}}
              }
            },
            ["subagent_id", "name", "message"]
          ),
        annotations: write([]),
        method: :post,
        route: {TriggerController, :create, []}
      },
      %{
        name: "update_trigger",
        title: "Update trigger",
        description: "Change a trigger's schedule, message, time zone or where it posts, or enable/disable it.",
        inputSchema:
          schema(
            %{
              trigger_id: %{type: "integer"},
              name: %{type: "string"},
              cron: %{type: "string"},
              timezone: %{type: "string"},
              fire_at: %{type: "string"},
              event_filter: %{type: "object"},
              message: %{type: "string"},
              conversation_key: %{type: "string"},
              enabled: %{type: "boolean"},
              post_to: %{
                type: "object",
                description: "Post each run's answer to a chat: {connection: id or name, chat: chat id, e.g. a Slack channel id}. The connection must be kept to this subagent's Agent or open to every Agent. null stops posting.",
                properties: %{connection: %{type: "string"}, chat: %{type: "string"}}
              }
            },
            ["trigger_id"]
          ),
        annotations: write(idempotent: true),
        method: :patch,
        route: {TriggerController, :update, [{"trigger_id", "id"}]}
      },
      %{
        name: "delete_trigger",
        title: "Delete trigger",
        description: "Delete a trigger; it stops firing.",
        inputSchema: schema(%{trigger_id: %{type: "integer"}}, ["trigger_id"]),
        annotations: write(destructive: true, idempotent: true),
        method: :delete,
        route: {TriggerController, :delete, [{"trigger_id", "id"}]}
      },
      %{
        name: "list_hooks",
        title: "List webhooks",
        description: "Inbound webhooks: URLs a third-party service POSTs to, each starting runs on a subagent.",
        inputSchema: schema(%{}),
        annotations: @read,
        method: :get,
        route: {HookController, :index, []},
        link: :hooks
      },
      %{
        name: "create_hook",
        title: "Create webhook",
        description:
          "An inbound webhook for a subagent. The result's url is what the other service POSTs to; message_path and conversation_key_path pick fields out of its JSON body.",
        inputSchema:
          schema(
            %{
              subagent_id: @subagent_id,
              name: %{type: "string"},
              message_path: %{type: "string", description: "Dot path to the message in the body, e.g. data.text."},
              conversation_key_path: %{type: "string", description: "Dot path to a conversation key in the body."}
            },
            ["subagent_id", "name"]
          ),
        annotations: write([]),
        method: :post,
        route: {HookController, :create, []},
        force: %{"signing_secret" => nil, "signature_type" => "none"},
        link: :hooks
      },
      %{
        name: "delete_hook",
        title: "Delete webhook",
        description: "Delete an inbound webhook; its URL stops working.",
        inputSchema: schema(%{hook_id: %{type: "integer"}}, ["hook_id"]),
        annotations: write(destructive: true, idempotent: true),
        method: :delete,
        route: {HookController, :delete, [{"hook_id", "id"}]}
      },
      %{
        name: "list_workers",
        title: "List workers",
        description: "Connected and asleep workers: what each serves (llm, tools), its tools, gard and Agents. Needs a key over every Agent.",
        inputSchema: schema(%{}),
        annotations: @read,
        method: :get,
        route: {WorkerController, :index, []},
        admin: true
      },
      %{
        name: "list_api_keys",
        title: "List API keys",
        description: "The account's API and worker keys, by name, with their scope. Tokens are never listed. Needs a key over every Agent.",
        inputSchema: schema(%{}),
        annotations: @read,
        method: :get,
        route: {ApiKeyController, :index, []},
        admin: true
      },
      %{
        name: "create_api_key",
        title: "Create API key",
        description:
          "Mint a key for an app or worker to use, scoped to some Agents. The token is in the result once and shows in this conversation; " <>
            "hand it straight to where it is used (an env var) and do not repeat it. Needs a key over every Agent.",
        inputSchema:
          schema(
            %{
              name: %{type: "string", description: "Unique, e.g. support-bot-worker."},
              agents: %{type: "array", items: %{type: "string"}, description: "Agent slugs it may use."}
            },
            ["name", "agents"]
          ),
        annotations: write([]),
        method: :post,
        route: {ApiKeyController, :create, []},
        admin: true,
        shape: :api_key
      },
      %{
        name: "revoke_api_key",
        title: "Revoke API key",
        description: "Revoke a key by name. Whatever uses it is cut off at once. Needs a key over every Agent.",
        inputSchema: schema(%{name: %{type: "string"}}, ["name"]),
        annotations: write(destructive: true, idempotent: true),
        method: :delete,
        route: {ApiKeyController, :delete, ["name"]},
        admin: true
      }
    ]
  end

  @doc "A tool by name."
  def get(name), do: Enum.find(all(), &(&1.name == name))

  @doc "The tool as `tools/list` gives it."
  def describe(tool), do: Map.take(tool, [:name, :title, :description, :inputSchema, :annotations])
end
