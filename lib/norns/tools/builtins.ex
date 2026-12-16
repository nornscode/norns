defmodule Norns.Tools.Builtins do
  @moduledoc "Built-in orchestrator-level tools, intercepted by the subagent process."

  alias Norns.Tools.Tool

  @names ~w(wait ask_human launch_agent list_agents list_runs inspect_run history_describe history_search history_query)

  def all do
    [wait(), ask_human(), launch_subagent(), list_subagents(), list_runs(), inspect_run(), history_describe(), history_search(), history_query()]
  end

  @doc "Built-ins that read the Agent's history (`Norns.History`)."
  def history_names, do: ~w(history_describe history_search history_query)

  @doc "Names of every built-in, in `all/0` order."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "Whether `name` is a built-in's — one the subagent process intercepts rather than dispatches."
  @spec builtin?(term()) :: boolean()
  def builtin?(name), do: name in @names

  defp wait do
    %Tool{
      name: "wait",
      description: "Pause execution for a specified number of seconds.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "seconds" => %{"type" => "integer", "description" => "Number of seconds to wait"},
          "reason" => %{"type" => "string", "description" => "Why the agent is waiting"}
        },
        "required" => ["seconds"]
      },
      source: :builtin
    }
  end

  defp ask_human do
    %Tool{
      name: "ask_human",
      description: "Ask the human a question and pause until they answer. Use this to confirm before taking an action with real side effects, or when a detail is ambiguous and guessing would be wrong. The run parks indefinitely until a reply arrives.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "question" => %{"type" => "string", "description" => "The question to ask the human"}
        },
        "required" => ["question"]
      },
      source: :builtin
    }
  end

  defp launch_subagent do
    %Tool{
      name: "launch_agent",
      description: "Launch another agent as a sub-task and wait for its result. The child agent will run asynchronously and the result will be returned when it completes. You may optionally pass context to give the child agent relevant history and data from the current conversation.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "agent_name" => %{"type" => "string", "description" => "Name of the agent to launch"},
          "message" => %{"type" => "string", "description" => "Message to send to the child agent"},
          "context" => %{
            "type" => "object",
            "description" => "Optional context to pass to the child agent",
            "properties" => %{
              "messages" => %{
                "type" => "array",
                "description" => "Relevant message history to seed the child agent's conversation",
                "items" => %{"type" => "object"}
              },
              "data" => %{
                "type" => "object",
                "description" => "Structured data the child agent needs (will be included as a system context message)"
              }
            }
          }
        },
        "required" => ["agent_name", "message"]
      },
      source: :builtin
    }
  end

  defp list_subagents do
    %Tool{
      name: "list_agents",
      description: "List all available agents that can be launched as sub-tasks.",
      input_schema: %{
        "type" => "object",
        "properties" => %{},
        "required" => []
      },
      source: :builtin
    }
  end

  defp list_runs do
    %Tool{
      name: "list_runs",
      description: "List recent runs across all agents, newest first: who ran, their status, the task they were given, and their output, error, or pending question. Use this to see what other agents are doing or have done.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "agent_name" => %{"type" => "string", "description" => "Only runs of this agent"},
          "status" => %{
            "type" => "string",
            "enum" => ["pending", "running", "waiting", "completed", "failed", "superseded"],
            "description" => "Only runs in this status. \"waiting\" means parked on a question for a human."
          },
          "limit" => %{"type" => "integer", "description" => "How many runs to return (default 20, max 50)"}
        },
        "required" => []
      },
      source: :builtin
    }
  end

  defp inspect_run do
    %Tool{
      name: "inspect_run",
      description: "Inspect one run in detail: its task, outcome, the tool calls it made, and detected problems such as loops or failing tools. Get run ids from list_runs or launch_agent results.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "run_id" => %{"type" => "integer", "description" => "The run to inspect"}
        },
        "required" => ["run_id"]
      },
      source: :builtin
    }
  end

  defp history_describe do
    %Tool{
      name: "history_describe",
      description: "Describe what this agent's history holds: every run and conversation it and its sibling agents have had, kept forever. Shows the subagents, run counts, date range, event types, and how to search or query it. Call this before history_search or history_query when you are not sure what is there.",
      input_schema: %{"type" => "object", "properties" => %{}, "required" => []},
      source: :builtin
    }
  end

  defp history_search do
    %Tool{
      name: "history_search",
      description: "Search everything said and done in past runs: user messages, your replies, tool calls and their results, outputs, errors, questions asked, and outcomes (how a run turned out, recorded afterwards). This is your memory. Use it to recall what someone told you, what you decided, or what a tool returned before. Returns the best matches with their run id and that run's outcome when one was recorded, so you can follow up with inspect_run or history_query.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string", "description" => ~s(Words to find. Web search syntax: "exact phrase", OR, -exclude.)},
          "agent_name" => %{"type" => "string", "description" => "Only runs of this agent"},
          "conversation" => %{"type" => "string", "description" => "Only runs in the conversation with this key"},
          "run_id" => %{"type" => "integer", "description" => "Only this run"},
          "event_types" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => Norns.History.searchable_event_types()},
            "description" => "Only these kinds of event. \"task\" is a run's opening message."
          },
          "since" => %{"type" => "string", "description" => "Only events at or after this ISO 8601 date or time"},
          "until" => %{"type" => "string", "description" => "Only events at or before this ISO 8601 date or time"},
          "limit" => %{"type" => "integer", "description" => "How many hits (default 10, max 50)"}
        },
        "required" => ["query"]
      },
      source: :builtin
    }
  end

  defp history_query do
    %Tool{
      name: "history_query",
      description: "Query this agent's history with filters, for questions search can't answer: counts, timelines, every call to a tool, or a run's events in order. Without group_by it returns rows; with group_by it returns one row per group with a count. history_describe lists every field.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "from" => %{"type" => "string", "enum" => ["events", "runs"], "description" => "Query events (one per message, reply, tool call or result) or runs"},
          "where" => %{
            "type" => "object",
            "description" => "Filters, all optional. Both: agent_name, conversation, run_id, since, until (ISO 8601), text (web search syntax). events: event_type (string or list), tool, is_error, outcome (label), from_sequence, to_sequence. runs: status, trigger, outcome (the run's newest outcome label, or \"any\" / \"none\").",
            "additionalProperties" => true
          },
          "group_by" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Count per group. events: event_type, tool, is_error, outcome, agent, run_id, conversation, day. runs: status, trigger, outcome, agent, conversation, day."
          },
          "order" => %{"type" => "string", "enum" => ["newest", "oldest", "count", "best", "worst"], "description" => "newest (default for rows), oldest, count (default with group_by), or best / worst (runs rows, by outcome score, to find what worked and what didn't)"},
          "limit" => %{"type" => "integer", "description" => "How many rows (default 20, max 100)"}
        },
        "required" => ["from"]
      },
      source: :builtin
    }
  end
end
