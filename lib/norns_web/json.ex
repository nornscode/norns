defmodule NornsWeb.JSON do
  @moduledoc "Serialization helpers for API responses."

  @doc """
  A subagent. `role` is its role in its agent's subagent graph, `"entry_point"`
  or `"subagent"`, when the caller worked it out (see `Norns.Subagents.Graph`);
  otherwise only a pinned role is known. `role_pinned` says whether the
  subagent's own `role` setting decided it.
  """
  def subagent(subagent, role \\ nil) do
    %{
      id: subagent.id,
      name: subagent.name,
      agent_id: subagent.agent_id,
      role: role || subagent.role,
      role_pinned: subagent.role != nil,
      family: subagent.family,
      definition_version: subagent.definition_version,
      purpose: subagent.purpose,
      system_prompt: subagent.system_prompt,
      model: subagent.model,
      context_strategy: Map.get(subagent.model_config || %{}, "context_strategy", "sliding_window"),
      context_window: Map.get(subagent.model_config || %{}, "context_window", 20),
      context_policy: Map.get(subagent.model_config || %{}, "context_policy"),
      max_steps: subagent.max_steps,
      archived_at: subagent.archived_at,
      inserted_at: subagent.inserted_at,
      updated_at: subagent.updated_at
    }
  end

  def run_group(group, opts \\ []) do
    base = %{
      id: group.id,
      agent_id: group.agent_id,
      name: group.name,
      status: group.status,
      budget_usd: group.budget_usd && Decimal.to_string(group.budget_usd, :normal),
      metadata: group.metadata || %{},
      created_by: group.created_by,
      closed_at: group.closed_at,
      inserted_at: group.inserted_at
    }

    if Keyword.get(opts, :detail, false) do
      %{usd: spent, unpriced: unpriced} = Norns.Runs.Groups.spend(group)

      Map.merge(base, %{
        runs: Norns.Runs.Groups.counts(group),
        spent_usd: spent |> Decimal.round(4) |> Decimal.to_string(:normal),
        unpriced: unpriced
      })
    else
      base
    end
  end

  def run(run) do
    %{
      id: run.id,
      subagent_id: run.subagent_id,
      agent_id: run.agent_id,
      conversation_id: run.conversation_id,
      parent_run_id: run.parent_run_id,
      origin_run_id: run.origin_run_id,
      superseded_by_run_id: run.superseded_by_run_id,
      origin: run.origin || %{},
      caller: run.caller || %{},
      definition_version: run.definition_version,
      depth: run.depth,
      gard_id: run.gard_id,
      group_id: run.group_id,
      status: run.status,
      trigger_type: run.trigger_type,
      input: run.input,
      output: run.output,
      failure_metadata: run.failure_metadata || %{},
      failure_inspector: Norns.Runs.failure_inspector(run),
      waiting_for: Norns.Runs.pending_question(run),
      outcomes: Enum.map(Norns.Runs.Outcomes.list(run.id), &outcome/1),
      input_tokens: run.input_tokens || 0,
      output_tokens: run.output_tokens || 0,
      cost: cost(Norns.Runs.cost(run)),
      total_cost: cost(Norns.Runs.cost(run, subagents: true)),
      inserted_at: run.inserted_at,
      updated_at: run.updated_at
    }
  end

  # Dollars as a decimal string, so no client rounds them through a float.
  defp cost(%{usd: usd, unpriced: unpriced}), do: %{usd: Decimal.to_string(usd, :normal), unpriced: unpriced}

  # Never includes the claim token — that's returned once, on create.
  def gard(gard) do
    %{
      id: gard.id,
      name: gard.name,
      status: gard.status,
      template: gard.template,
      agents: agents_json(gard.agent_ids),
      metadata: gard.metadata || %{},
      inserted_at: gard.inserted_at,
      updated_at: gard.updated_at
    }
  end

  # `secret: true` only on create — it is shown once.
  def serverless_worker(worker, opts \\ []) do
    base = %{
      id: worker.id,
      worker_id: worker.worker_id,
      wake_url: worker.wake_url,
      tools: worker.tools,
      capabilities: worker.capabilities,
      enabled: worker.enabled,
      agents: agents_json(worker.agent_ids),
      awake: Keyword.get(opts, :awake, false),
      last_woken_at: Keyword.get(opts, :last_woken_at),
      inserted_at: worker.inserted_at,
      updated_at: worker.updated_at
    }

    if Keyword.get(opts, :secret, false), do: Map.put(base, :secret, worker.secret), else: base
  end

  # A `agent_ids` column as the API shows it: "all" or the ids.
  defp agents_json(nil), do: "all"
  defp agents_json(ids), do: ids

  def run_webhook(webhook, opts \\ []) do
    base = %{
      id: webhook.id,
      url: webhook.url,
      agent_id: webhook.agent_id,
      events: webhook.events,
      enabled: webhook.enabled,
      inserted_at: webhook.inserted_at,
      updated_at: webhook.updated_at
    }

    if Keyword.get(opts, :secret, false), do: Map.put(base, :secret, webhook.secret), else: base
  end

  # Never the token: create adds it to this map itself, once.
  def agent(agent) do
    %{
      id: agent.id,
      name: agent.name,
      slug: agent.slug,
      archived_at: agent.archived_at,
      paused: Norns.Agents.Control.paused?(agent),
      paused_at: agent.paused_at,
      paused_reason: agent.paused_reason,
      paused_until: agent.paused_until,
      spend_caps: %{hourly_usd: usd(agent.hourly_cap_usd), daily_usd: usd(agent.daily_cap_usd)},
      workers: agent.workers,
      # provider => credential name; never the key.
      model_keys: agent.model_keys || %{},
      definition_owner: agent.definition_owner,
      inserted_at: agent.inserted_at
    }
  end

  def grant(grant) do
    %{
      id: grant.id,
      from: agent_ref(grant.from_agent),
      to: agent_ref(grant.to_agent),
      door: grant.door,
      created_by: grant.created_by,
      expires_at: grant.expires_at,
      inserted_at: grant.inserted_at
    }
  end

  @doc """
  A goal (`Norns.Goals`). With `detail: true`, also its spend, run count,
  metric readings and latest entries.
  """
  def goal(goal, opts \\ []) do
    base =
      goal
      |> Norns.Goals.describe()
      |> Map.merge(%{
        "agent_id" => goal.agent_id,
        "subagent_id" => goal.subagent_id,
        "created_by" => goal.created_by,
        "public_path" => Norns.Goals.public_path(goal),
        "public_tools" => goal.public_tools,
        "finished_at" => goal.finished_at,
        "inserted_at" => goal.inserted_at,
        "updated_at" => goal.updated_at
      })

    if opts[:detail] do
      spend = Norns.Goals.spend(goal)

      Map.merge(base, %{
        "spent_usd" => spend.usd |> Decimal.round(4) |> Decimal.to_string(:normal),
        "unpriced" => Enum.map(spend.unpriced, &Map.take(&1, [:model, :input_tokens, :output_tokens])),
        "runs" => Norns.Goals.run_count(goal),
        "report" => goal |> Norns.Goals.entries(kind: "report", limit: 1) |> Enum.map(&Norns.Goals.describe_entry/1) |> List.first(),
        "metric_series" => Norns.Goals.metric_series(goal),
        "recent_changes" => goal |> Norns.Goals.entries(limit: 20) |> Enum.map(&Norns.Goals.describe_entry/1)
      })
    else
      base
    end
  end

  defp agent_ref(%Norns.Agents.Agent{} = agent), do: %{id: agent.id, slug: agent.slug, name: agent.name}
  defp agent_ref(_), do: nil

  defp usd(nil), do: nil
  defp usd(%Decimal{} = d), do: Decimal.to_string(d, :normal)

  def api_key(key) do
    %{
      name: key.name,
      scope: key.scope,
      spend_caps: %{hourly_usd: usd(key.hourly_cap_usd), daily_usd: usd(key.daily_cap_usd)},
      inserted_at: key.inserted_at
    }
  end

  def gard_port(port) do
    %{
      id: port.id,
      internal_port: port.internal_port,
      url: port.url,
      name: port.name,
      protocol: port.protocol
    }
  end

  def hook(hook) do
    %{
      id: hook.id,
      subagent_id: hook.subagent_id,
      name: hook.name,
      token: hook.token,
      path: "/api/v2/hooks/#{hook.token}",
      message_path: hook.message_path,
      conversation_key_path: hook.conversation_key_path,
      signature_type: hook.signature_type,
      enabled: hook.enabled,
      inserted_at: hook.inserted_at,
      updated_at: hook.updated_at
    }
  end

  def trigger(trigger) do
    %{
      id: trigger.id,
      subagent_id: trigger.subagent_id,
      name: trigger.name,
      kind: trigger.kind,
      cron: trigger.cron,
      timezone: trigger.timezone,
      event: trigger.event,
      event_filter: trigger.event_filter,
      message: trigger.message,
      conversation_key: trigger.conversation_key,
      enabled: trigger.enabled,
      last_fired_at: trigger.last_fired_at,
      fire_at: trigger.fire_at,
      next_fire_at: Norns.Schedules.next_fire(trigger),
      self_scheduled: trigger.self_scheduled,
      post_to: post_to(trigger.reply_to),
      created_by_run_id: trigger.created_by_run_id,
      inserted_at: trigger.inserted_at,
      updated_at: trigger.updated_at
    }
  end

  defp post_to(%{"connection" => connection, "address" => %{"chat" => chat}}),
    do: %{connection: connection, chat: chat}

  defp post_to(_), do: nil

  def tool(tool) do
    %{
      name: tool.name,
      description: tool.description,
      # Included here, unlike in the event log: a subagent author needs the
      # shape of a call, and this is fetched once rather than per step.
      input_schema: tool.input_schema,
      source: Norns.Tools.Catalog.source(tool),
      side_effect: tool.side_effect?,
      pack: Map.get(tool, :pack),
      credentials: Map.get(tool, :credentials) || []
    }
  end

  @doc "An outcome event, flattened: what was recorded and when."
  def outcome(event) do
    %{
      sequence: event.sequence,
      label: event.payload["label"],
      score: event.payload["score"],
      text: event.payload["text"],
      key: event.payload["key"],
      by: event.payload["by"] || %{},
      inserted_at: event.inserted_at
    }
  end

  def run_event(event) do
    %{
      id: event.id,
      sequence: event.sequence,
      event_type: event.event_type,
      payload: event.payload,
      source: event.source,
      inserted_at: event.inserted_at
    }
  end

  def conversation(conversation) do
    %{
      id: conversation.id,
      subagent_id: conversation.subagent_id,
      key: conversation.key,
      summary: conversation.summary,
      message_count: conversation.message_count,
      token_estimate: conversation.token_estimate,
      inserted_at: conversation.inserted_at,
      updated_at: conversation.updated_at
    }
  end
end
