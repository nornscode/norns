defmodule Norns.Agents.ProcessSubagentTest do
  use Norns.DataCase, async: false

  alias Norns.Runs
  alias Norns.Agents.Process, as: AgentProcess
  alias Norns.TestWorker.LLM

  setup do
    tenant = create_tenant()
    agent = create_agent(tenant)

    %{tenant: tenant, agent: agent}
  end

  defp subscribe_and_send(pid, agent_id, content) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{agent_id}")
    AgentProcess.send_message(pid, content)
  end

  defp wait_for(event, timeout \\ 5000) do
    receive do
      {^event, payload} -> payload
    after
      timeout -> flunk("Did not receive #{event} within #{timeout}ms")
    end
  end

  describe "list_agents tool" do
    test "returns available agents excluding self", %{tenant: tenant, agent: agent} do
      _other_agent = create_agent(tenant, %{name: "helper-agent", purpose: "Helps with tasks"})

      LLM.set_responses([
        # LLM calls list_agents
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_list", "name" => "list_agents", "input" => %{}}
          ],
          stop_reason: "tool_use"
        },
        # LLM completes after seeing the result
        %{
          content: [%{"type" => "text", "text" => "Found agents."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "List agents")
      wait_for(:completed)

      state = AgentProcess.get_state(pid)
      assert state.status == :idle

      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)
      event_types = Enum.map(events, & &1.event_type)

      assert "tool_call" in event_types
      assert "tool_result" in event_types

      # Find the tool_result event for list_agents
      tool_result = Enum.find(events, &(&1.event_type == "tool_result" && &1.payload["name"] == "list_agents"))
      assert tool_result != nil

      assert tool_result.payload["kind"] == "list_agents"
      agent_names = Enum.map(tool_result.payload["data"]["agents"], & &1["name"])

      # Should include other agent but NOT self
      assert "helper-agent" in agent_names
      refute agent.name in agent_names
    end
  end

  describe "list_runs and inspect_run tools" do
    defp tool_use(id, name, input) do
      %{content: [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}], stop_reason: "tool_use"}
    end

    defp tool_result(pid, name) do
      state = AgentProcess.get_state(pid)
      Enum.find(Runs.list_events(state.run_id), &(&1.event_type == "tool_result" && &1.payload["name"] == name))
    end

    test "an agent can list another agent's runs and inspect one", %{tenant: tenant, agent: agent} do
      other = create_agent(tenant, %{name: "busy-agent"})

      {:ok, other_run} =
        Runs.create_run(%{
          tenant_id: tenant.id,
          agent_id: other.id,
          trigger_type: "message",
          status: "completed",
          input: %{"user_message" => "fix the build"},
          output: "fixed"
        })

      LLM.set_responses([
        tool_use("call_runs", "list_runs", %{"agent_name" => "busy-agent"}),
        tool_use("call_inspect", "inspect_run", %{"run_id" => other_run.id}),
        %{content: [%{"type" => "text", "text" => "busy-agent fixed the build."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "what is busy-agent up to?")
      wait_for(:completed)

      listed = tool_result(pid, "list_runs")
      assert listed.payload["is_error"] == false
      assert [%{"run_id" => run_id, "task" => "fix the build", "output" => "fixed"}] = listed.payload["data"]["runs"]
      assert run_id == other_run.id

      inspected = tool_result(pid, "inspect_run")
      assert inspected.payload["is_error"] == false
      assert inspected.payload["data"]["run_id"] == other_run.id
      assert inspected.payload["data"]["verdict"] == "completed"
      assert inspected.payload["data"]["task"] == "fix the build"
    end

    test "an unknown run comes back as a tool error and the run continues", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        tool_use("call_inspect", "inspect_run", %{"run_id" => 999_999_999}),
        %{content: [%{"type" => "text", "text" => "no such run"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "inspect it")
      wait_for(:completed)

      result = tool_result(pid, "inspect_run")
      assert result.payload["is_error"] == true
      assert result.payload["kind"] == "inspect_run_error"
      assert result.payload["data"]["error"] == "run_not_found"
    end

    test "allow_inspect_runs=false denies both tools", %{tenant: tenant} do
      agent =
        create_agent(tenant, %{
          name: "blind-agent",
          model_config: %{"subagents" => %{"allow_inspect_runs" => false}}
        })

      LLM.set_responses([
        tool_use("call_runs", "list_runs", %{}),
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "look around")
      wait_for(:completed)

      result = tool_result(pid, "list_runs")
      assert result.payload["is_error"] == true
      assert result.payload["data"]["error"] == "inspect_runs_disabled"
      refute Map.has_key?(result.payload["data"], "runs")

      state = AgentProcess.get_state(pid)
      denied = Enum.find(Runs.list_events(state.run_id), &(&1.event_type == "subagent_inspect_denied"))
      assert denied.payload["requesting_agent_id"] == agent.id
      assert denied.payload["tool_name"] == "list_runs"
      assert denied.payload["reason"] == "inspect_runs_disabled"
    end

    test "allowed reads are not audited as decisions", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        tool_use("call_runs", "list_runs", %{}),
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "look around")
      wait_for(:completed)

      state = AgentProcess.get_state(pid)
      refute Enum.any?(Runs.list_events(state.run_id), &(&1.event_type == "subagent_inspect_denied"))
    end
  end

  describe "launch_agent tool" do
    test "launches child agent and returns its output", %{tenant: tenant, agent: agent} do
      _child_agent = create_agent(tenant, %{name: "child-agent", purpose: "Child worker"})

      LLM.set_responses([
        # Parent: calls launch_agent
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_launch",
              "name" => "launch_agent",
              "input" => %{"agent_name" => "child-agent", "message" => "Do the thing"}
            }
          ],
          stop_reason: "tool_use"
        },
        # Child agent: responds (the script is shared, child picks up next response)
        %{
          content: [%{"type" => "text", "text" => "Child completed the task."}],
          stop_reason: "end_turn"
        },
        # Parent: uses the child result
        %{
          content: [%{"type" => "text", "text" => "Done, child said it completed."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "Launch child")
      wait_for(:completed)

      state = AgentProcess.get_state(pid)
      assert state.status == :idle

      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)
      event_types = Enum.map(events, & &1.event_type)

      assert "tool_call" in event_types
      assert "subagent_launched" in event_types

      launched = Enum.find(events, &(&1.event_type == "subagent_launched"))
      assert launched.payload["child_agent_name"] == "child-agent"
      assert launched.payload["tool_call_id"] == "call_launch"
    end

    test "tool result carries the child's run id so the parent can inspect it",
         %{tenant: tenant, agent: agent} do
      _child_agent = create_agent(tenant, %{name: "traceable-child"})

      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_launch",
              "name" => "launch_agent",
              "input" => %{"agent_name" => "traceable-child", "message" => "work"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "child output here"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "parent done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "Launch child")
      wait_for(:completed)

      events = Runs.list_events(AgentProcess.get_state(pid).run_id)

      payload =
        events
        |> Enum.find(&(&1.event_type == "tool_result" && &1.payload["name"] == "launch_agent"))
        |> Map.fetch!(:payload)

      assert payload["kind"] == "subagent_completed"
      assert payload["data"]["status"] == "completed"
      assert payload["content"] == "child output here"

      # The run id must actually resolve, and point at the child, not the parent.
      child_run = Runs.get_run!(payload["data"]["run_id"])
      assert child_run.depth == 1
      assert child_run.parent_run_id == AgentProcess.get_state(pid).run_id
      assert child_run.origin_run_id == child_run.parent_run_id
      assert child_run.origin == %{"kind" => "launch", "run_id" => child_run.parent_run_id}
    end

    test "a child run records its parent and depth", %{tenant: tenant, agent: agent} do
      _child_agent = create_agent(tenant, %{name: "lineage-child"})

      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_launch",
              "name" => "launch_agent",
              "input" => %{"agent_name" => "lineage-child", "message" => "work"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      parent_run_id = AgentProcess.get_state(pid).run_id
      parent_run = Runs.get_run!(parent_run_id)

      # A user-initiated run is a root.
      assert parent_run.depth == 0
      assert parent_run.parent_run_id == nil

      launched =
        Runs.list_events(parent_run_id)
        |> Enum.find(&(&1.event_type == "subagent_launched"))

      child_run = Runs.get_run!(String.to_integer(launched.payload["child_run_id"]))
      assert child_run.depth == 1
      assert child_run.parent_run_id == parent_run_id
    end

    test "rejects self-launch", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_self",
              "name" => "launch_agent",
              "input" => %{"agent_name" => agent.name, "message" => "Launch myself"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [%{"type" => "text", "text" => "Got an error."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "Launch self")
      wait_for(:completed)

      state = AgentProcess.get_state(pid)
      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)

      tool_result = Enum.find(events, &(&1.event_type == "tool_result" && &1.payload["name"] == "launch_agent"))
      assert tool_result.payload["is_error"] == true
      assert tool_result.payload["kind"] == "subagent_self"
      assert tool_result.payload["content"] == ""
    end

    test "passes context to child agent via launch_agent tool", %{tenant: tenant, agent: agent} do
      _child_agent = create_agent(tenant, %{name: "context-child", purpose: "Receives context"})

      LLM.set_responses([
        # Parent: calls launch_agent with context
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_ctx",
              "name" => "launch_agent",
              "input" => %{
                "agent_name" => "context-child",
                "message" => "Process this ticket",
                "context" => %{
                  "messages" => [
                    %{"role" => "user", "content" => "Original ticket: printer is broken"},
                    %{"role" => "assistant", "content" => "I'll route this to the right team."}
                  ],
                  "data" => %{"ticket_id" => "T-123", "priority" => "high"}
                }
              }
            }
          ],
          stop_reason: "tool_use"
        },
        # Child agent responds
        %{
          content: [%{"type" => "text", "text" => "Ticket T-123 resolved."}],
          stop_reason: "end_turn"
        },
        # Parent completes
        %{
          content: [%{"type" => "text", "text" => "Child resolved the ticket."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "Handle ticket")
      wait_for(:completed)

      state = AgentProcess.get_state(pid)
      assert state.status == :idle

      # Verify the subagent_launched event includes context
      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)
      launched = Enum.find(events, &(&1.event_type == "subagent_launched"))
      assert launched != nil
      assert launched.payload["context"]["data"]["ticket_id"] == "T-123"
      assert length(launched.payload["context"]["messages"]) == 2

      # Verify child run was created with context in its input
      child_run_id = launched.payload["child_run_id"]
      child_run = Runs.get_run!(child_run_id)
      assert child_run.input["context"] != nil
      assert child_run.input["context"]["data"]["ticket_id"] == "T-123"

      # Verify child run's events show the context was used
      child_events = Runs.list_events(child_run.id)
      llm_request = Enum.find(child_events, &(&1.event_type == "llm_request"))
      assert llm_request != nil
      messages = llm_request.payload["messages"]

      # Should contain inherited messages + data message + user message
      assert length(messages) >= 4

      # Check inherited messages are present
      assert Enum.any?(messages, fn m ->
        m["content"] == "Original ticket: printer is broken" || m[:content] == "Original ticket: printer is broken"
      end)

      # The data context is forwarded as a kinded message, not prose: core
      # never writes the preamble — the LLM worker renders it.
      assert Enum.any?(messages, fn m ->
        (m["kind"] || m[:kind]) == "inherited_context" and
          get_in(m["content"] || m[:content], ["ticket_id"]) == "T-123"
      end)
    end

    test "launch_agent works without context (backward compatible)", %{tenant: tenant, agent: agent} do
      _child_agent = create_agent(tenant, %{name: "no-ctx-child", purpose: "No context"})

      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_noctx",
              "name" => "launch_agent",
              "input" => %{"agent_name" => "no-ctx-child", "message" => "Do something"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [%{"type" => "text", "text" => "Done."}],
          stop_reason: "end_turn"
        },
        %{
          content: [%{"type" => "text", "text" => "Child finished."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "Launch without context")
      wait_for(:completed)

      state = AgentProcess.get_state(pid)
      assert state.status == :idle

      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)
      launched = Enum.find(events, &(&1.event_type == "subagent_launched"))
      assert launched != nil
      # No context field in the event
      refute Map.has_key?(launched.payload, "context")
    end

    test "rejects not-found agent", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_nf",
              "name" => "launch_agent",
              "input" => %{"agent_name" => "nonexistent-agent", "message" => "Hello"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{
          content: [%{"type" => "text", "text" => "Agent not found."}],
          stop_reason: "end_turn"
        }
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "Launch nonexistent")
      wait_for(:completed)

      state = AgentProcess.get_state(pid)
      run = Runs.get_run!(state.run_id)
      events = Runs.list_events(run.id)

      tool_result = Enum.find(events, &(&1.event_type == "tool_result" && &1.payload["name"] == "launch_agent"))
      assert tool_result.payload["is_error"] == true
      assert tool_result.payload["kind"] == "subagent_not_found"
    end
  end

  describe "subagent policy" do
    defp policy_agent(tenant, subagents) do
      create_agent(tenant, %{
        name: "policed-agent-#{System.unique_integer([:positive])}",
        model_config: %{"subagents" => subagents}
      })
    end

    defp launch_response(target, id \\ "call_launch") do
      %{
        content: [
          %{
            "type" => "tool_use",
            "id" => id,
            "name" => "launch_agent",
            "input" => %{"agent_name" => target, "message" => "do it"}
          }
        ],
        stop_reason: "tool_use"
      }
    end

    defp list_response(id \\ "call_list") do
      %{
        content: [%{"type" => "tool_use", "id" => id, "name" => "list_agents", "input" => %{}}],
        stop_reason: "tool_use"
      }
    end

    defp done_response, do: %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}

    defp run_events(pid) do
      state = AgentProcess.get_state(pid)
      Runs.list_events(state.run_id)
    end

    defp launch_tool_result(events) do
      Enum.find(events, &(&1.event_type == "tool_result" && &1.payload["name"] == "launch_agent"))
    end

    test "open mode can launch a same-tenant agent", %{tenant: tenant} do
      target = create_agent(tenant, %{name: "target-open"})
      agent = policy_agent(tenant, %{"mode" => "open"})

      LLM.set_responses([launch_response(target.name), done_response(), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      events = run_events(pid)
      assert Enum.any?(events, &(&1.event_type == "subagent_launch_allowed"))
      refute Enum.any?(events, &(&1.event_type == "subagent_launch_denied"))
    end

    test "max_depth=0 denies any launch from a root run", %{tenant: tenant} do
      target = create_agent(tenant, %{name: "target-too-deep"})
      agent = policy_agent(tenant, %{"mode" => "open", "max_depth" => 0})

      LLM.set_responses([launch_response(target.name), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      events = run_events(pid)
      denied = Enum.find(events, &(&1.event_type == "subagent_launch_denied"))

      assert denied.payload["reason"] == "max_depth"
      assert denied.payload["target_agent_name"] == target.name
      assert launch_tool_result(events).payload["is_error"] == true

      # Denied means denied — no child run should exist.
      refute Enum.any?(events, &(&1.event_type == "subagent_launched"))
    end

    test "the depth limit is checked before the child is spawned", %{tenant: tenant} do
      target = create_agent(tenant, %{name: "target-never-spawned"})
      agent = policy_agent(tenant, %{"mode" => "open", "max_depth" => 0})

      before = Runs.list_runs(target.id) |> length()

      LLM.set_responses([launch_response(target.name), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      assert Runs.list_runs(target.id) |> length() == before
    end

    test "a launch within the depth limit is allowed", %{tenant: tenant} do
      target = create_agent(tenant, %{name: "target-in-depth"})
      agent = policy_agent(tenant, %{"mode" => "open", "max_depth" => 1})

      LLM.set_responses([launch_response(target.name), done_response(), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      events = run_events(pid)
      assert Enum.any?(events, &(&1.event_type == "subagent_launch_allowed"))
      refute Enum.any?(events, &(&1.event_type == "subagent_launch_denied"))
    end

    test "allowlist mode allows a listed target", %{tenant: tenant} do
      target = create_agent(tenant, %{name: "target-listed"})
      agent = policy_agent(tenant, %{"mode" => "allowlist", "allowed_agents" => [target.name]})

      LLM.set_responses([launch_response(target.name), done_response(), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      assert Enum.any?(run_events(pid), &(&1.event_type == "subagent_launch_allowed"))
    end

    test "allowlist mode denies an unlisted target", %{tenant: tenant} do
      target = create_agent(tenant, %{name: "target-unlisted"})
      agent = policy_agent(tenant, %{"mode" => "allowlist", "allowed_agents" => ["someone-else"]})

      LLM.set_responses([launch_response(target.name), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      events = run_events(pid)
      denied = Enum.find(events, &(&1.event_type == "subagent_launch_denied"))

      assert denied.payload["reason"] == "not_allowlisted"
      assert denied.payload["target_agent_name"] == target.name
      assert denied.payload["mode"] == "allowlist"
      assert denied.payload["requesting_agent_id"] == agent.id

      assert launch_tool_result(events).payload["is_error"] == true
    end

    test "disabled mode denies any launch", %{tenant: tenant} do
      target = create_agent(tenant, %{name: "target-disabled"})
      agent = policy_agent(tenant, %{"mode" => "disabled"})

      LLM.set_responses([launch_response(target.name), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      events = run_events(pid)
      denied = Enum.find(events, &(&1.event_type == "subagent_launch_denied"))

      assert denied.payload["reason"] == "disabled"
      assert launch_tool_result(events).payload["kind"] == "subagent_denied"
      assert launch_tool_result(events).payload["data"]["reason"] == "disabled"
    end

    test "a cross-tenant target is never launchable", %{tenant: tenant} do
      other_tenant = create_tenant()
      foreign = create_agent(other_tenant, %{name: "foreign-agent"})
      agent = policy_agent(tenant, %{"mode" => "open"})

      LLM.set_responses([launch_response(foreign.name), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "go")
      wait_for(:completed)

      result = launch_tool_result(run_events(pid))
      assert result.payload["is_error"] == true
      assert result.payload["kind"] == "subagent_not_found"
    end

    test "allow_list_agents=false denies listing", %{tenant: tenant} do
      _other = create_agent(tenant, %{name: "visible-agent"})
      agent = policy_agent(tenant, %{"allow_list_agents" => false})

      LLM.set_responses([list_response(), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "who is there")
      wait_for(:completed)

      events = run_events(pid)
      denied = Enum.find(events, &(&1.event_type == "subagent_list_denied"))

      assert denied.payload["reason"] == "list_agents_disabled"

      result = Enum.find(events, &(&1.event_type == "tool_result" && &1.payload["name"] == "list_agents"))
      assert result.payload["is_error"] == true
      refute result.payload["content"] =~ "visible-agent"
    end

    test "listing is allowed by default and audited", %{tenant: tenant} do
      _other = create_agent(tenant, %{name: "listable-agent"})
      agent = policy_agent(tenant, %{"mode" => "open"})

      LLM.set_responses([list_response(), done_response()])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      subscribe_and_send(pid, agent.id, "who is there")
      wait_for(:completed)

      events = run_events(pid)
      assert Enum.any?(events, &(&1.event_type == "subagent_list_allowed"))

      result = Enum.find(events, &(&1.event_type == "tool_result" && &1.payload["name"] == "list_agents"))
      assert Enum.any?(result.payload["data"]["agents"], &(&1["name"] == "listable-agent"))
    end
  end

  describe "subagent_conversation" do
    defp team_agent(tenant, prefix, config \\ %{}) do
      create_agent(tenant, %{name: "#{prefix}-#{System.unique_integer([:positive])}", model_config: config})
    end

    defp launch_with(target, id, message) do
      %{
        content: [
          %{
            "type" => "tool_use",
            "id" => id,
            "name" => "launch_agent",
            "input" => %{"agent_name" => target, "message" => message}
          }
        ],
        stop_reason: "tool_use"
      }
    end

    defp ask_response(question) do
      %{
        content: [
          %{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => question}}
        ],
        stop_reason: "tool_use"
      }
    end

    defp runs_of(agent) do
      from(r in Norns.Runs.Run, where: r.agent_id == ^agent.id, order_by: [asc: r.id])
      |> Repo.all()
      |> Repo.preload(:conversation)
    end

    # Two assignments to `coder`, in two runs of one lead conversation.
    defp assign_twice(tenant, coder) do
      lead = team_agent(tenant, "lead")

      LLM.set_responses([launch_with(coder.name, "call_1", "first task"), done_response(), done_response()])
      {:ok, pid} = AgentProcess.start_link(agent_id: lead.id, tenant_id: tenant.id, conversation_key: "session")
      subscribe_and_send(pid, lead.id, "start")
      wait_for(:completed)

      LLM.set_responses([launch_with(coder.name, "call_2", "second task"), done_response(), done_response()])
      AgentProcess.send_message(pid, "continue")
      wait_for(:completed)

      pid
    end

    test "per_launch stays the default: every launch starts fresh", %{tenant: tenant} do
      coder = team_agent(tenant, "coder")
      assign_twice(tenant, coder)

      assert [first, second] = runs_of(coder)
      refute first.conversation_id == second.conversation_id
    end

    test "per_parent lands every launch from one conversation in one child conversation", %{tenant: tenant} do
      coder = team_agent(tenant, "coder", %{"subagent_conversation" => "per_parent"})
      pid = assign_twice(tenant, coder)

      session_id = AgentProcess.get_state(pid).conversation_id
      assert [first, second] = runs_of(coder)
      assert first.conversation_id == second.conversation_id
      assert first.conversation.key == "subagent:#{session_id}"

      # The second assignment was made with the first still in view.
      request = second.id |> Runs.list_events() |> Enum.find(&(&1.event_type == "llm_request"))
      contents = Enum.map(request.payload["messages"], & &1["content"])
      assert "first task" in contents
      assert "second task" in contents
    end

    test "a launch while the per_parent child is still working is refused as busy", %{tenant: tenant} do
      coder = team_agent(tenant, "coder", %{"subagent_conversation" => "per_parent"})
      lead = team_agent(tenant, "lead")

      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_a", "name" => "launch_agent",
              "input" => %{"agent_name" => coder.name, "message" => "first"}},
            %{"type" => "tool_use", "id" => "call_b", "name" => "launch_agent",
              "input" => %{"agent_name" => coder.name, "message" => "second"}}
          ],
          stop_reason: "tool_use"
        },
        # The coder parks on a question, so it is certainly still busy when
        # the second launch arrives, however the timing falls.
        ask_response("Allow bash `make`?"),
        done_response(),
        done_response()
      ])

      coder_id = coder.id
      lead_id = lead.id
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{coder_id}")
      {:ok, pid} = AgentProcess.start_link(agent_id: lead.id, tenant_id: tenant.id, conversation_key: "session")
      subscribe_and_send(pid, lead.id, "go")

      assert_receive {:waiting_for_user, %{agent_id: ^coder_id}}, 5000
      session_id = AgentProcess.get_state(pid).conversation_id
      {:ok, coder_pid} = Norns.Agents.Registry.lookup(tenant.id, coder.id, "subagent:#{session_id}")
      assert :ok = AgentProcess.reply_to_human(coder_pid, "yes")

      assert_receive {:completed, %{agent_id: ^lead_id}}, 5000

      results =
        pid
        |> run_events()
        |> Enum.filter(&(&1.event_type == "tool_result" && &1.payload["name"] == "launch_agent"))
        |> Map.new(&{&1.payload["tool_call_id"], &1.payload})

      assert results["call_a"]["kind"] == "subagent_completed"
      assert results["call_b"]["kind"] == "subagent_busy"
      assert results["call_b"]["is_error"]
      assert results["call_b"]["data"] == %{"agent_name" => coder.name}

      # One writer: the refused launch started nothing.
      assert [_] = runs_of(coder)
    end

    test "a launch is never delivered as the answer to the child's question", %{tenant: tenant} do
      coder = team_agent(tenant, "coder", %{"subagent_conversation" => "per_parent"})
      lead = team_agent(tenant, "lead")

      {:ok, lead_pid} = AgentProcess.start_link(agent_id: lead.id, tenant_id: tenant.id, conversation_key: "session")
      key = "subagent:#{AgentProcess.get_state(lead_pid).conversation_id}"

      # The coder, parked on a permission question from an earlier assignment
      # the lead has since stopped waiting on.
      LLM.set_responses([ask_response("Allow bash `rm -rf build`?")])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{coder.id}")
      {:ok, coder_pid} = AgentProcess.start_link(agent_id: coder.id, tenant_id: tenant.id, conversation_key: key)
      {:ok, coder_run_id} = AgentProcess.send_message(coder_pid, "clean the build")
      assert_receive {:waiting_for_user, %{question: "Allow bash `rm -rf build`?"}}, 5000

      # Delivered as an answer, this would read as the user saying yes.
      LLM.set_responses([launch_with(coder.name, "call_launch", "yes, go ahead"), done_response()])
      lead_id = lead.id
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{lead_id}")
      {:ok, _} = AgentProcess.send_message(lead_pid, "carry on")
      assert_receive {:completed, %{agent_id: ^lead_id}}, 5000

      result = launch_tool_result(run_events(lead_pid))
      assert result.payload["kind"] == "subagent_busy"
      assert result.payload["is_error"]

      # Still parked on its own question, which nobody has answered.
      state = AgentProcess.get_state(coder_pid)
      assert state.status == :waiting
      assert state.run_id == coder_run_id

      coder_run = Runs.get_run!(coder_run_id)
      assert coder_run.status == "waiting"
      assert %{"question" => "Allow bash `rm -rf build`?"} = Runs.pending_question(coder_run)

      refute coder_run_id
             |> Runs.list_events()
             |> Enum.any?(&(&1.event_type == "tool_result" && &1.payload["name"] == "ask_human"))

      assert [_] = runs_of(coder)
    end

    test "a child still working when the step's timer fires does not fail the parent", %{tenant: tenant} do
      helper = team_agent(tenant, "helper")
      lead = team_agent(tenant, "lead")

      LLM.set_responses([
        launch_with(helper.name, "call_launch", "take your time"),
        # The helper parks on a question: as long as a person takes, which
        # is no measure of whether a worker is still there.
        ask_response("Allow bash `make`?"),
        done_response(),
        done_response()
      ])

      helper_id = helper.id
      lead_id = lead.id
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{helper_id}")
      {:ok, pid} = AgentProcess.start_link(agent_id: lead.id, tenant_id: tenant.id, conversation_key: "session")
      subscribe_and_send(pid, lead.id, "go")
      assert_receive {:waiting_for_user, %{agent_id: ^helper_id}}, 5000

      # What five minutes of waiting delivers.
      send(pid, {:task_timeout, :tools})
      assert AgentProcess.get_state(pid).status == :awaiting_tools

      [child] = runs_of(helper)
      {:ok, helper_pid} = Norns.Agents.Registry.lookup(tenant.id, helper.id, child.conversation.key)
      assert :ok = AgentProcess.reply_to_human(helper_pid, "yes")

      assert_receive {:completed, %{agent_id: ^lead_id}}, 5000
      assert launch_tool_result(run_events(pid)).payload["kind"] == "subagent_completed"
      assert Runs.get_run!(AgentProcess.get_state(pid).run_id).status == "completed"
    end

    test "a live child saves the parent even when its own bookkeeping has drifted", %{tenant: tenant} do
      # The belt to the braces above. If the process loses track of which
      # pending task is the sub-agent, the timer used to read that as a
      # vanished worker and kill a run whose child was alive and parked on a
      # question — which is what it did in production, with the tracking
      # intact and no record of which half disagreed. The log is the second
      # opinion: a child that is running or waiting is positive evidence that
      # nothing disconnected.
      helper = team_agent(tenant, "helper")
      lead = team_agent(tenant, "lead")

      LLM.set_responses([
        launch_with(helper.name, "call_launch", "take your time"),
        ask_response("Allow bash `make`?"),
        done_response(),
        done_response()
      ])

      helper_id = helper.id
      lead_id = lead.id
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{helper_id}")
      {:ok, pid} = AgentProcess.start_link(agent_id: lead.id, tenant_id: tenant.id, conversation_key: "session")
      subscribe_and_send(pid, lead.id, "go")
      assert_receive {:waiting_for_user, %{agent_id: ^helper_id}}, 5000

      # Mislabel the pending task so the first check reads it as a worker's,
      # leaving the live-child check to be the only thing standing between a
      # parked child and a dead parent.
      :sys.replace_state(pid, fn state ->
        tasks = Map.new(state.pending_tool_tasks.tasks, fn {id, {_kind, tc}} -> {id, {:worker, tc}} end)
        %{state | pending_tool_tasks: %{state.pending_tool_tasks | tasks: tasks}}
      end)

      send(pid, {:task_timeout, :tools})
      assert AgentProcess.get_state(pid).status == :awaiting_tools
      assert Runs.get_run!(AgentProcess.get_state(pid).run_id).status == "running"

      [child] = runs_of(helper)
      {:ok, helper_pid} = Norns.Agents.Registry.lookup(tenant.id, helper.id, child.conversation.key)
      assert :ok = AgentProcess.reply_to_human(helper_pid, "yes")

      assert_receive {:completed, %{agent_id: ^lead_id}}, 5000
      assert Runs.get_run!(AgentProcess.get_state(pid).run_id).status == "completed"
    end

    test "a hung worker with no child to vouch for it still fails the parent", %{tenant: tenant} do
      # The cost of the second opinion is a timer that re-arms, so this makes
      # sure it still fires when nothing is alive to justify the delay.
      slow = %Norns.TestWorker.Tool{
        name: "slow_tool",
        description: "never answers in time",
        input_schema: %{},
        handler: fn _ -> Process.sleep(60_000) end
      }

      {:ok, worker} = Norns.TestWorker.start_link(tenant: tenant.id, name: nil, tools: [slow])
      # The worker is linked to the test process, so it can die between the
      # alive check and the stop; either way it is gone.
      on_exit(fn ->
        try do
          GenServer.stop(worker)
        catch
          :exit, _ -> :ok
        end
      end)

      lead = team_agent(tenant, "lead")

      LLM.set_responses([
        %{
          content: [%{"type" => "tool_use", "id" => "call_1", "name" => "slow_tool", "input" => %{}}],
          stop_reason: "tool_use"
        }
      ])

      lead_id = lead.id
      {:ok, pid} = AgentProcess.start_link(agent_id: lead.id, tenant_id: tenant.id, conversation_key: "session")
      subscribe_and_send(pid, lead.id, "go")

      wait_for(:tool_call)
      send(pid, {:task_timeout, :tools})

      assert_receive {:error, %{agent_id: ^lead_id}}, 5000
      assert Runs.get_run!(AgentProcess.get_state(pid).run_id).status == "failed"
    end
  end
end
