defmodule Norns.Tools.Builtins do
  @moduledoc "Built-in orchestrator-level tools, intercepted by the subagent process."

  alias Norns.Tools.Tool

  @names ~w(wait ask_human launch_agent list_agents inspect_run history_describe history_search history_query schedule list_schedules cancel_schedule ask_agent publish goal_read goal_update milestone_complete milestone_verdict)

  # Offered only to a subagent whose `builtins` names them; leaving `builtins`
  # out (every built-in) does not include these.
  @opt_in ~w(ask_agent publish)

  def all do
    [wait(), ask_human(), launch_subagent(), list_subagents(), inspect_run(), history_describe(), history_search(), history_query(), schedule(), list_schedules(), cancel_schedule(), ask_agent(), publish(), goal_read(), goal_update(), milestone_complete(), milestone_verdict()]
  end

  @doc "Built-ins a subagent gets only by naming them in `builtins`."
  def opt_in_names, do: @opt_in

  @doc "Built-ins that manage the subagent's own schedules (`Norns.Schedules`)."
  def schedule_names, do: ~w(schedule list_schedules cancel_schedule)

  @doc """
  Built-ins for goals (`Norns.Goals`). The first three are offered only
  while the subagent has an active goal; `milestone_verdict` only while it
  is the checker of one.
  """
  def goal_names, do: ~w(goal_read goal_update milestone_complete milestone_verdict)

  @doc "Built-ins that publish to the event bus (`Norns.Events`)."
  def event_names, do: ~w(publish)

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
          "wait" => %{
            "type" => "boolean",
            "description" =>
              "Default true: wait for the child's result. false: start it and go on; its result arrives later as a " <>
                "new message in this conversation. Use false to run a team of children you will hear back from one by one."
          },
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

  defp publish do
    %Tool{
      name: "publish",
      description: "Publish an event for other agents to react to: something happened that others may care about (a pull request is waiting for review, a report is ready, a check failed). It goes out as <your Agent>.<event>; your own Agent's event triggers get it, and other Agents' only if your Agent granted them. You don't wait for anyone: it is fire and forget. Returns how many subscribers it reached now and how many will get it once they are free.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "event" => %{"type" => "string", "description" => "A short name: lowercase letters, digits and _ . : -, e.g. pr_waiting"},
          "payload" => %{"type" => "object", "description" => "What subscribers need to act on it, as plain fields (urls, ids, a one-line summary)"}
        },
        "required" => ["event"]
      },
      source: :builtin
    }
  end

  defp ask_agent do
    %Tool{
      name: "ask_agent",
      description: "Ask another agent a question and wait for its answer. The other agent must have granted this agent access at one of its doors. Its owner's agent answers with what it is allowed to share, and may decline. The result says how it ended: answered (with the answer), declined, no_grant (no permission to ask that agent), timed_out (no answer by the deadline) or failed.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "agent" => %{"type" => "string", "description" => "The agent to ask, by its slug"},
          "door" => %{"type" => "string", "description" => "Which of its doors to ask at. Optional when this agent is granted only one."},
          "message" => %{"type" => "string", "description" => "The question or request, with the context the other agent needs to answer it"},
          "deadline_minutes" => %{"type" => "integer", "description" => "How long to wait for an answer before giving up (default 240, max 10080)"}
        },
        "required" => ["agent", "message"]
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

  defp inspect_run do
    %Tool{
      name: "inspect_run",
      description: "Inspect one run in detail: its task, outcome, the tool calls it made, and detected problems such as loops or failing tools. Get run ids from history_query (from: runs), history_search or launch_agent results.",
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
      description: "Query this agent's history with filters, for questions search can't answer: recent runs and what they are doing (from: runs, where: {status: \"waiting\"} for runs parked on a question), counts, timelines, every call to a tool, or a run's events in order. Without group_by it returns rows; with group_by it returns one row per group with a count. history_describe lists every field.",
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

  defp schedule do
    %Tool{
      name: "schedule",
      description: "Schedule a message to yourself for later: a one-time follow-up (at, or in_minutes) or a recurring one (cron). When it fires, a new turn starts in this same conversation with your message, and your reply goes wherever this conversation's replies go. Use it to check back on something, send a reminder you promised, or do a regular check-in. Returns the schedule's id and when it next fires.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "message" => %{"type" => "string", "description" => "What to tell yourself when it fires: enough context to act on it without remembering, e.g. \"Ask Dana whether the invoice from Acme was paid; she said she'd chase it Monday.\""},
          "at" => %{"type" => "string", "description" => "One-time: an ISO 8601 date and time, like 2026-12-18T09:00:00. Without an offset it is read in timezone."},
          "in_minutes" => %{"type" => "integer", "description" => "One-time: this many minutes from now."},
          "cron" => %{"type" => "string", "description" => "Recurring: a five-field cron expression read in timezone, like \"0 9 * * 1\" for Mondays at 9:00."},
          "timezone" => %{"type" => "string", "description" => "IANA time zone for at and cron, like America/Toronto. Default UTC."},
          "name" => %{"type" => "string", "description" => "A short label, shown in list_schedules and on the dashboard."}
        },
        "required" => ["message"]
      },
      source: :builtin
    }
  end

  defp list_schedules do
    %Tool{
      name: "list_schedules",
      description: "List the schedules you have made with schedule that are still to fire, with their ids, messages and next firing times, and the current time.",
      input_schema: %{"type" => "object", "properties" => %{}, "required" => []},
      source: :builtin
    }
  end

  defp cancel_schedule do
    %Tool{
      name: "cancel_schedule",
      description: "Cancel one of your schedules, by the id schedule or list_schedules gave.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "schedule_id" => %{"type" => "integer", "description" => "The schedule to cancel"}
        },
        "required" => ["schedule_id"]
      },
      source: :builtin
    }
  end

  defp goal_read do
    %Tool{
      name: "goal_read",
      description: "Read your goal in full: the target, the checks that say it is done, the metric and its latest value, deadline, budget and spend, milestones with their checks, your status note, and the most recent changes. Your goal is also summarized in your instructions; read this when you need the details or the recent history.",
      input_schema: %{"type" => "object", "properties" => %{}, "required" => []},
      source: :builtin
    }
  end

  defp goal_update do
    %Tool{
      name: "goal_update",
      description: "Update your goal. Write a progress report for the people following the goal, write a new status note (replaces the old one; keep it short: where things stand, what you learned, what you will do next, so a fresh run can pick up from it), record the metric's latest reading, add or drop pending milestones, or mark the goal done once no milestone is pending. Every change is kept in the goal's log. You cannot abandon the goal, move its deadline or change its budget: ask a person for that.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "note" => %{"type" => "string", "description" => "The new status note, replacing the current one. Under about 300 words."},
          "report" => %{"type" => "string", "description" => "A progress report for the people following this goal, shown at the top of its page. Plain English, a few short lines, no jargon or ids they wouldn't know: what got done, what is waiting on them (with links), what is blocked and why. Write a fresh one at the end of any run that changed something; it replaces the last one on the page."},
          "review" => %{"type" => "string", "description" => "A review of the goal so far, for the log: what worked, what didn't, what you will change. Write one when asked to review."},
          "metric_value" => %{"type" => "number", "description" => "The metric's latest reading, as measured now"},
          "add_milestones" => %{
            "type" => "array",
            "description" => "Milestones to add at the end of the plan",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "title" => %{"type" => "string"},
                "check" => %{"type" => "string", "description" => "What shows it is reached, concretely enough to check"},
                "due_at" => %{"type" => "string", "description" => "ISO 8601 date, optional"},
                "needs_approval" => %{"type" => "boolean", "description" => "A person must approve it before it counts"}
              },
              "required" => ["title", "check"]
            }
          },
          "drop_milestones" => %{"type" => "array", "items" => %{"type" => "integer"}, "description" => "Ids of pending milestones to drop from the plan"},
          "status" => %{"type" => "string", "enum" => ["done"], "description" => "Mark the goal done. Only when every done_when check holds and no milestone is pending."}
        },
        "required" => []
      },
      source: :builtin
    }
  end

  defp milestone_complete do
    %Tool{
      name: "milestone_complete",
      description: "Mark one of your goal's pending milestones done. Give the evidence that its check passed: numbers, links, what you looked at. Do not complete a milestone you have not checked. If the goal has a checker, or the milestone needs a person's approval, it waits for that before it counts; a milestone sent back is pending again with the reason in check_result.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "milestone_id" => %{"type" => "integer", "description" => "The milestone, by the id goal_read gives"},
          "evidence" => %{"type" => "string", "description" => "What shows the milestone's check passed"}
        },
        "required" => ["milestone_id", "evidence"]
      },
      source: :builtin
    }
  end

  defp milestone_verdict do
    %Tool{
      name: "milestone_verdict",
      description: "Record your verdict on a milestone you were asked to check: whether its check passed on the evidence given and what you could verify yourself. Be strict: pass only what you are confident holds. A fail sends it back to the working agent with your reason.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "milestone_id" => %{"type" => "integer"},
          "pass" => %{"type" => "boolean"},
          "reason" => %{"type" => "string", "description" => "What you checked and why it passes or fails"}
        },
        "required" => ["milestone_id", "pass", "reason"]
      },
      source: :builtin
    }
  end
end
