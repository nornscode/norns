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

  alias NornsWeb.{AgentController, ConversationController, RunController, SubagentController, ToolController, TriggerController}

  @agent %{type: "string", description: "The Agent's slug (e.g. \"pls\") or id."}
  @run_id %{type: "integer", description: "The run's id."}
  @subagent_id %{type: "integer", description: "The subagent's id."}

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
            "An app that pushes its definition when it boots will overwrite this on its next deploy.",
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
        route: {AgentController, :put_definition, ["agent"]}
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
        description: "Answer a run that is waiting on a person (its ask_human question).",
        inputSchema: schema(%{run_id: @run_id, answer: %{type: "string"}}, ["run_id", "answer"]),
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
    ]
  end

  @doc "A tool by name."
  def get(name), do: Enum.find(all(), &(&1.name == name))

  @doc "The tool as `tools/list` gives it."
  def describe(tool), do: Map.take(tool, [:name, :title, :description, :inputSchema, :annotations])
end
