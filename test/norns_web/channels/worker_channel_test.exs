defmodule NornsWeb.WorkerChannelTest do
  use NornsWeb.ChannelCase, async: false

  alias NornsWeb.{WorkerSocket, WorkerChannel}
  alias Norns.Workers.WorkerRegistry

  setup do
    account = create_account()
    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "test-key")
    token = key.token

    {:ok, socket} = connect(WorkerSocket, %{"token" => token})

    %{socket: socket, account: account}
  end

  describe "drain" do
    test "marks the worker draining so it is skipped by dispatch", %{socket: socket, account: account} do
      {:ok, _, socket} =
        subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
          "worker_id" => "draining-worker",
          "tools" => [%{"name" => "t", "description" => "t", "input_schema" => %{}}],
          "capabilities" => ["llm", "tools"]
        })

      ref = push(socket, "drain", %{})
      assert_reply ref, :ok

      assert [%{worker_id: "draining-worker", draining: true}] = WorkerRegistry.connected_workers(account.id)

      {:ok, task_id} = WorkerRegistry.dispatch_task(account.id, "t", %{}, from_pid: self())
      refute_push "tool_task", %{"task_id" => ^task_id}, 50

      WorkerRegistry.unregister_worker(account.id, "draining-worker")
    end
  end

  describe "join" do
    test "worker joins with tools", %{socket: socket} do
      tools = [%{"name" => "my_tool", "description" => "Does stuff", "input_schema" => %{}}]

      assert {:ok, _reply, _socket} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
                 "worker_id" => "test-worker",
                 "tools" => tools
               })

      # Cleanup
      WorkerRegistry.unregister_worker(socket.assigns.account_id, "test-worker")
    end

    test "worker joins with capabilities and receives llm tasks", %{socket: socket, account: account} do
      {:ok, _, _socket} =
        subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
          "worker_id" => "llm-worker",
          "tools" => [],
          "capabilities" => ["llm"]
        })

      {:ok, task_id, _} =
        WorkerRegistry.dispatch_llm_task(account.id, %{
          model: "claude-sonnet-4-20250514",
          system_prompt: "You are helpful.",
          messages: [%{role: "user", content: "hello"}],
          opts: [],
          subagent_id: 11,
          run_id: 22,
          step: 1
        }, from_pid: self())

      assert_push "llm_task", task, 1_000
      assert (task["task_id"] || task[:task_id]) == task_id
      assert (task["model"] || task[:model]) == "claude-sonnet-4-20250514"
      assert (task["system_prompt"] || task[:system_prompt]) == "You are helpful."
      messages = task["messages"] || task[:messages]
      message = List.first(messages)
      assert (message["role"] || message[:role]) == "user"
      assert (message["content"] || message[:content]) == "hello"
      assert (task["subagent_id"] || task[:subagent_id]) == 11
      assert (task["run_id"] || task[:run_id]) == 22
      assert (task["step"] || task[:step]) == 1

      WorkerRegistry.unregister_worker(account.id, "llm-worker")
    end

    # Routing is by capability, tool name and gard — never by subagent — so a
    # worker that lists several subagents at join serves every one of them.
    test "a worker serving several agents gets the work of each, in its gard", %{socket: socket, account: account} do
      {:ok, gard} = Norns.Gards.create_gard(%{account_id: account.id, name: "team"})
      subagents = for name <- ["sleipnir", "sleipnir-explore", "sleipnir-code"], do: create_subagent(account, %{name: name})

      {:ok, _, _socket} =
        subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
          "worker_id" => "team-worker",
          "tools" => [%{"name" => "read_file", "description" => "Reads a file", "input_schema" => %{}}],
          "capabilities" => ["llm", "tools"],
          "agents" => Enum.map(subagents, &%{"name" => &1.name}),
          "gard" => gard.id,
          "claim_token" => gard.claim_token
        })

      for subagent <- subagents do
        {:ok, llm_task_id, _} =
          WorkerRegistry.dispatch_llm_task(
            account.id,
            %{model: "m", system_prompt: "p", messages: [], subagent_id: subagent.id, run_id: 1, step: 1},
            from_pid: self(),
            gard: gard.id
          )

        assert_push "llm_task", llm_task, 1_000
        assert (llm_task["task_id"] || llm_task[:task_id]) == llm_task_id
        assert (llm_task["subagent_id"] || llm_task[:subagent_id]) == subagent.id

        {:ok, tool_task_id} =
          WorkerRegistry.dispatch_task(account.id, "read_file", %{},
            from_pid: self(),
            subagent_id: subagent.id,
            run_id: 1,
            gard: gard.id
          )

        assert_push "tool_task", tool_task, 1_000
        assert (tool_task["task_id"] || tool_task[:task_id]) == tool_task_id
        assert (tool_task["subagent_id"] || tool_task[:subagent_id]) == subagent.id
      end

      WorkerRegistry.unregister_worker(account.id, "team-worker")
    end

    test "rejects join without worker_id", %{socket: socket} do
      assert {:error, %{reason: "invalid_registration", code: "missing_worker_id_or_tools"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{})
    end

    test "a tool may name its pack, which must be a short lowercase name", %{socket: socket} do
      tool = %{"name" => "provision", "description" => "x", "input_schema" => %{}, "pack" => "coding"}

      assert {:ok, _reply, _socket} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{"worker_id" => "pack-worker", "tools" => [tool]})

      WorkerRegistry.unregister_worker(socket.assigns.account_id, "pack-worker")

      for bad <- ["", "Coding Tools", 7] do
        assert {:error, %{code: "invalid_tools"}} =
                 subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
                   "worker_id" => "bad-pack-worker",
                   "tools" => [Map.put(tool, "pack", bad)]
                 })
      end
    end

    test "rejects join with invalid tool definitions", %{socket: socket} do
      assert {:error, %{reason: "invalid_registration", code: "invalid_tools"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
                 "worker_id" => "bad-worker",
                 "tools" => [%{"name" => "", "description" => "oops", "input_schema" => %{}}]
               })
    end
  end

  describe "tool_result" do
    test "delivers result to waiting process", %{socket: socket, account: account} do
      tools = [%{"name" => "rpc_tool", "description" => "RPC", "input_schema" => %{}}]

      {:ok, _, socket} =
        subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
          "worker_id" => "rpc-worker",
          "tools" => tools
        })

      # Dispatch a task from a test "subagent"
      {:ok, task_id} =
        WorkerRegistry.dispatch_task(account.id, "rpc_tool", %{"arg" => "val"}, from_pid: self())

      # Simulate worker responding
      push(socket, "tool_result", %{
        "task_id" => task_id,
        "status" => "ok",
        "result" => "rpc done"
      })

      # Wait a bit for the message to be processed
      Process.sleep(100)

      assert {:ok, "rpc done"} = WorkerRegistry.await_result(task_id, 1000)

      WorkerRegistry.unregister_worker(account.id, "rpc-worker")
    end

    test "normalizes llm result payloads for waiting processes", %{socket: socket, account: account} do
      {:ok, _, socket} =
        subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
          "worker_id" => "llm-result-worker",
          "tools" => [],
          "capabilities" => ["llm"]
        })

      {:ok, task_id, _} =
        WorkerRegistry.dispatch_llm_task(account.id, %{
          model: "claude-sonnet-4-20250514",
          system_prompt: "You are helpful.",
          messages: [%{role: "user", content: "hello"}],
          opts: []
        }, from_pid: self())

      assert_push "llm_task", _task, 1_000

      push(socket, "tool_result", %{
        "task_id" => task_id,
        "status" => "ok",
        "content" => [%{"type" => "text", "text" => "done"}],
        "finish_reason" => "stop",
        "usage" => %{"input_tokens" => 1, "output_tokens" => 2}
      })

      assert {:ok,
              %{
                "content" => [%{"type" => "text", "text" => "done"}],
                "finish_reason" => "stop",
                "usage" => %{"input_tokens" => 1, "output_tokens" => 2}
              }} = WorkerRegistry.await_result(task_id, 1_000)

      WorkerRegistry.unregister_worker(account.id, "llm-result-worker")
    end
  end

  describe "socket authentication" do
    test "rejects connection without token" do
      assert :error = connect(WorkerSocket, %{})
    end

    test "rejects connection with invalid token" do
      assert :error = connect(WorkerSocket, %{"token" => "bad"})
    end
  end

  describe "a key scoped to a gard worker" do
    setup %{account: account} do
      {:ok, gard} = Norns.Gards.create_gard(%{account_id: account.id, name: "box"})

      {:ok, key} =
        Norns.Accounts.create_api_key(account.id, %{
          name: "box-worker",
          scope: %{"kind" => "worker", "gard_id" => gard.id, "capabilities" => ["tools"]}
        })

      {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})
      %{gard: gard, key: key, scoped_socket: socket}
    end

    defp join_params(gard, overrides \\ %{}) do
      Map.merge(
        %{
          "worker_id" => "box-worker",
          "tools" => [%{"name" => "sh", "description" => "shell", "input_schema" => %{}}],
          "capabilities" => ["tools"],
          "gard" => gard.id,
          "claim_token" => gard.claim_token
        },
        overrides
      )
    end

    test "joins its gard within its capabilities, with the claim token still required",
         %{scoped_socket: socket, account: account, gard: gard} do
      assert {:error, %{code: "gard_claim_failed"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", join_params(gard, %{"claim_token" => "wrong"}))

      {:ok, _, _joined} = subscribe_and_join(socket, WorkerChannel, "worker:lobby", join_params(gard))

      assert [%{worker_id: "box-worker", gard: gard_id}] = WorkerRegistry.connected_workers(account.id)
      assert gard_id == gard.id

      {:ok, task_id} = WorkerRegistry.dispatch_task(account.id, "sh", %{}, from_pid: self(), gard: gard.id)
      assert_push "tool_task", %{task_id: ^task_id}, 1_000

      WorkerRegistry.unregister_worker(account.id, "box-worker")
    end

    test "cannot declare a capability the key does not carry", %{scoped_socket: socket, gard: gard} do
      assert {:error, %{reason: "capabilities_exceed_key_scope", code: "key_scope"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", join_params(gard, %{"capabilities" => ["llm", "tools"]}))
    end

    test "cannot join without its gard or with another one", %{scoped_socket: socket, account: account, gard: gard} do
      assert {:error, %{reason: "gard_not_in_key_scope", code: "key_scope"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", join_params(gard, %{"gard" => nil, "claim_token" => nil}))

      {:ok, other} = Norns.Gards.create_gard(%{account_id: account.id, name: "other"})

      assert {:error, %{reason: "gard_not_in_key_scope", code: "key_scope"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", join_params(other))
    end

    test "a revoked key's connection is closed, and a join on it is refused",
         %{scoped_socket: socket, account: account, gard: gard} do
      {:ok, _, joined} = subscribe_and_join(socket, WorkerChannel, "worker:lobby", join_params(gard))
      ref = Process.monitor(joined.channel_pid)

      :ok = Norns.Accounts.revoke_api_key(account.id, "box-worker")

      assert_push "key_revoked", %{}
      assert_receive {:DOWN, ^ref, :process, _, _}, 1_000
      Process.sleep(50)
      assert WorkerRegistry.connected_workers(account.id) == []

      # The socket that was open before the revocation cannot join again.
      assert {:error, %{reason: "key_revoked", code: "key_scope"}} =
               subscribe_and_join(socket, WorkerChannel, "worker:lobby", join_params(gard))
    end

    test "does not open the agent socket", %{key: key} do
      assert :error = connect(NornsWeb.SubagentSocket, %{"token" => key.token})
    end
  end
  describe "agents" do
    @tool [%{"name" => "t", "description" => "t", "input_schema" => %{}}]

    defp join_lobby(socket, worker_id, extra \\ %{}) do
      subscribe_and_join(socket, WorkerChannel, "worker:lobby", Map.merge(%{"worker_id" => worker_id, "tools" => @tool}, extra))
    end

    defp agents_of(account_id, worker_id) do
      account_id |> WorkerRegistry.connected_workers() |> Enum.find(&(&1.worker_id == worker_id)) |> Map.get(:agents)
    end

    test "a worker that names no agent serves the default agent", %{socket: socket, account: account} do
      default = Norns.Agents.default_agent!(account.id)
      {:ok, _, _} = join_lobby(socket, "legacy")
      assert agents_of(account.id, "legacy") == [default.id]
      WorkerRegistry.unregister_worker(account.id, "legacy")
    end

    test "an older SDK's subagent list under agents is not read as a scope", %{socket: socket, account: account} do
      default = Norns.Agents.default_agent!(account.id)
      {:ok, _, _} = join_lobby(socket, "old-sdk", %{"agents" => [%{"name" => "bot", "system_prompt" => "p"}]})
      assert agents_of(account.id, "old-sdk") == [default.id]
      WorkerRegistry.unregister_worker(account.id, "old-sdk")
    end

    test "a worker may opt into all agents or several by slug", %{socket: socket, account: account} do
      {:ok, goodhype} = Norns.Agents.create_agent(account.id, %{name: "GoodHype"})
      default = Norns.Agents.default_agent!(account.id)

      {:ok, _, _} = join_lobby(socket, "shared", %{"agents" => "all"})
      assert agents_of(account.id, "shared") == :all

      {:ok, _, _} = join_lobby(socket, "two", %{"agents" => ["default", goodhype.slug]})
      assert agents_of(account.id, "two") == Enum.sort([default.id, goodhype.id])

      assert {:error, %{code: "invalid_agents"}} = join_lobby(socket, "bad", %{"agents" => ["nope"]})

      WorkerRegistry.unregister_worker(account.id, "shared")
      WorkerRegistry.unregister_worker(account.id, "two")
    end

    test "a key over some realms joins within them", %{account: account} do
      {:ok, goodhype} = Norns.Agents.create_agent(account.id, %{name: "GoodHype"})

      {:ok, key} =
        Norns.Accounts.create_api_key(account.id, %{name: "gh", scope: %{"kind" => "api", "agents" => [goodhype.id]}})

      {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})

      assert {:error, %{reason: "agents_exceed_key_scope"}} = join_lobby(socket, "greedy", %{"agents" => "all"})

      {:ok, _, _} = join_lobby(socket, "gh-worker")
      assert agents_of(account.id, "gh-worker") == [goodhype.id]

      # A gard of another agent is not this key's to claim.
      {:ok, gard} = Norns.Gards.create_gard(%{account_id: account.id, name: "fulla-box"})

      assert {:error, %{reason: "gard_not_in_key_agents"}} =
               join_lobby(socket, "box", %{"gard" => gard.id, "claim_token" => gard.claim_token})

      WorkerRegistry.unregister_worker(account.id, "gh-worker")
    end

    test "a gard's worker serves the gard's realms", %{socket: socket, account: account} do
      {:ok, gard} = Norns.Gards.create_gard(%{account_id: account.id, name: "shared-box", agents: "all"})

      {:ok, _, _} = join_lobby(socket, "box", %{"gard" => gard.id, "claim_token" => gard.claim_token})
      assert agents_of(account.id, "box") == :all

      WorkerRegistry.unregister_worker(account.id, "box")
    end
  end
end
