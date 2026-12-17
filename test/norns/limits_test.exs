defmodule Norns.LimitsTest do
  use Norns.DataCase, async: false

  alias Norns.{Agents, Repo, Retention, Runs}
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM

  defmodule TestLimits do
    @behaviour Norns.Limits

    defp conf, do: :persistent_term.get({__MODULE__, :conf})

    @impl true
    def check_llm(call) do
      send(conf().pid, {:check_llm, call})
      conf()[:check_llm] || :ok
    end

    @impl true
    def record_usage(call), do: send(conf().pid, {:usage, call})

    @impl true
    def check_new_agent(account_id) do
      send(conf().pid, {:new_agent, account_id})
      conf()[:new_agent] || :ok
    end

    @impl true
    def retention_days(_account_id), do: conf()[:days]
  end

  setup do
    account = create_account()
    subagent = create_subagent(account)
    agent = Agents.default_agent!(account.id)

    Application.put_env(:norns, :limits, TestLimits)
    on_exit(fn -> Application.delete_env(:norns, :limits) end)

    %{account: account, subagent: subagent, agent: agent}
  end

  defp limits(conf), do: :persistent_term.put({TestLimits, :conf}, Map.put(conf, :pid, self()))

  defp done(text \\ "done"), do: %{content: [%{"type" => "text", "text" => text}], stop_reason: "end_turn"}

  defp await_end do
    receive do
      {:completed, _} -> :completed
      {:error, payload} -> {:error, payload}
    after
      5000 -> flunk("run did not end")
    end
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  test "each logged model call is reported once, with its event, model and tokens", %{account: account, subagent: subagent, agent: agent} do
    limits(%{})
    LLM.set_responses([done()])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "hi")
    assert await_end() == :completed

    assert_received {:check_llm, %{account_id: account_id, agent_id: agent_id, run_id: ^run_id}}
    assert account_id == account.id and agent_id == agent.id

    assert_received {:usage, call}
    assert call.run_id == run_id and call.agent_id == agent.id and call.step == 1
    assert call.usage["input_tokens"] > 0
    assert call.shared_worker == false
    [event] = run_id |> Runs.list_events() |> Enum.filter(&(&1.event_type == "llm_response"))
    assert call.event_id == event.id
    refute_received {:usage, _}
  end

  test "a refused call fails the run with the reason and pauses the Agent", %{account: account, subagent: subagent, agent: agent} do
    limits(%{check_llm: {:refuse, "credits_exhausted", "Out of credits."}})
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "hi")
    assert {:error, _} = await_end()

    run = Runs.get_run!(run_id)
    assert run.status == "failed"
    assert run.failure_metadata["error_code"] == "credits_exhausted"
    refute_received {:usage, _}

    eventually(fn -> Agents.get_agent(account.id, agent.id).paused_reason == "credits_exhausted" end)
    assert Agents.get_agent(account.id, agent.id).paused_until == nil
  end

  test "an Agent over the account's limit is neither created nor restored", %{account: account} do
    limits(%{})
    {:ok, other} = Agents.create_agent(account.id, %{name: "Other"})
    :ok = Agents.archive_agent(account.id, other)

    limits(%{new_agent: {:error, "Your plan allows 3 Agents."}})
    assert {:error, cs} = Agents.create_agent(account.id, %{name: "Fourth"})
    assert {"Your plan allows 3 Agents.", _} = cs.errors[:agents]
    assert Agents.get_agent_by_slug(account.id, "fourth") == nil

    assert {:error, %Ecto.Changeset{}} = Agents.restore_agent(account.id, other.id)
    assert Agents.get_agent(account.id, other.id).archived_at != nil
  end

  describe "retention" do
    defp run_at(account, subagent, status, days_ago) do
      {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, status: status, trigger_type: "message"})
      {:ok, _} = Runs.append_event(run, %{event_type: "user_message", payload: %{"content" => "hi", "step" => 0}})
      at = DateTime.add(DateTime.utc_now(), -days_ago * 86_400, :second)
      Repo.update_all(from(r in Runs.Run, where: r.id == ^run.id), set: [updated_at: at, inserted_at: at])
      run
    end

    test "deletes finished runs older than the account's period, with their events", %{account: account, subagent: subagent} do
      old = run_at(account, subagent, "completed", 40)
      old_failed = run_at(account, subagent, "failed", 31)
      recent = run_at(account, subagent, "completed", 5)
      waiting = run_at(account, subagent, "waiting", 90)

      limits(%{days: 30})
      assert Retention.prune() == %{account.id => 2}

      assert Runs.get_run(old.id) == nil
      assert Runs.get_run(old_failed.id) == nil
      assert Runs.list_events(old.id) == []
      assert Runs.get_run(recent.id)
      assert Runs.get_run(waiting.id)
    end

    test "keeps everything without a period", %{account: account, subagent: subagent} do
      old = run_at(account, subagent, "completed", 400)
      limits(%{days: nil})
      assert Retention.prune() == %{}
      assert Runs.get_run(old.id)
    end
  end
end
