defmodule Norns.Subagents.ProcessOAuthTest do
  @moduledoc """
  A tool that declares an OAuth credential gets a stand-in the gateway swaps
  for the token of the person the run acts for; when that person hasn't
  signed in, the run parks and asks them to, and carries on once they have.
  """

  use Norns.DataCase, async: false

  alias Norns.OAuth
  alias Norns.Runs
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool

  setup do
    Norns.OAuthStub.install()
    account = create_account()
    agent = Norns.Agents.default_agent!(account.id)

    subagent =
      create_subagent(account, %{
        agent_id: agent.id,
        model_config: %{"tools" => %{"credentials" => ["gmail"]}}
      })

    {:ok, provider} =
      OAuth.create_provider(
        %{
          account_id: account.id,
          name: "google",
          preset: "google",
          client_id: "cid",
          token_url: "http://localhost/token",
          userinfo_url: "http://localhost/userinfo"
        },
        "shh"
      )

    {:ok, _} =
      Norns.Credentials.create_credential(%{
        "account_id" => account.id,
        "name" => "gmail",
        "every_agent" => true,
        "oauth_provider" => "google",
        "hosts" => ["gmail.googleapis.com"]
      })

    tool = %Tool{
      name: "gmail_search",
      description: "Search the caller's mail",
      input_schema: %{},
      credentials: ["gmail"],
      handler: fn _ -> {:ok, "3 messages"} end
    }

    {:ok, worker} =
      Norns.TestWorker.start_link(account: account.id, name: nil, tools: [tool], observer: self())

    on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, agent: agent, subagent: subagent, provider: provider}
  end

  defp origin(sender) do
    %{
      "kind" => "channel",
      "connection" => "slack-acme",
      "channel" => "dm",
      "sender" => sender,
      "sender_name" => "Dana",
      "address" => %{"chat" => "D1", "dm" => true}
    }
  end

  defp start(ctx, origin) do
    {:ok, run_id} =
      Registry.send_message(ctx.account.id, ctx.subagent.id, "what's in my inbox?",
        origin: origin,
        trigger_type: "channel",
        conversation_key: "c-#{System.unique_integer([:positive])}"
      )

    run_id
  end

  defp await(run_id) do
    receive do
      {:completed, %{run_id: ^run_id}} -> Runs.get_run!(run_id)
      {:error, %{run_id: ^run_id} = payload} -> flunk("run failed: #{inspect(payload)}")
    after
      5_000 -> flunk("run did not complete")
    end
  end

  defp wait_for_status(run_id, status, tries \\ 50) do
    run = Runs.get_run!(run_id)

    cond do
      run.status == status -> run
      tries == 0 -> flunk("run #{run_id} is #{run.status}, not #{status}")
      true -> Process.sleep(20) && wait_for_status(run_id, status, tries - 1)
    end
  end

  defp call_gmail(n \\ 1) do
    calls =
      for i <- 1..n do
        %{
          content: [
            %{"type" => "tool_use", "id" => "t#{i}", "name" => "gmail_search", "input" => %{}}
          ],
          stop_reason: "tool_use"
        }
      end

    LLM.set_responses(
      calls ++ [%{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}]
    )
  end

  defp connect(ctx, person_id) do
    "https://norns.test/s/" <> token =
      OAuth.sign_in_link(
        ctx.account.id,
        ctx.agent.id,
        ctx.provider,
        %{"id" => person_id, "name" => "Dana"},
        nil
      )

    {:ok, link, provider, _} = OAuth.verify_link(token)

    state =
      OAuth.authorize_url(link, provider)
      |> URI.parse()
      |> Map.get(:query)
      |> URI.decode_query()
      |> Map.fetch!("state")

    {:ok, _grant, _} = OAuth.complete(state, "good")
  end

  test "a connected person's call goes out with a stand-in the gateway resolves to their token",
       ctx do
    connect(ctx, "slack-acme:U1")
    call_gmail()
    run = await(start(ctx, origin("U1")))

    assert_received {:tool_task,
                     %{
                       tool_name: "gmail_search",
                       credentials: %{"gmail" => "nst_" <> _ = stand_in}
                     }}

    assert {:ok, "access-1", _credential, %{"p" => "slack-acme:U1"}} =
             Norns.Credentials.resolve(stand_in, "gmail.googleapis.com")

    # Never in the log.
    refute Enum.any?(Runs.list_events(run.id), &(inspect(&1.payload) =~ "access-1"))
  end

  test "a sign-in finished for another run in the conversation does not resume this one", ctx do
    call_gmail(1)
    run_id = start(ctx, origin("U1"))
    assert_receive {:waiting_for_user, %{question: _}}, 5_000
    run = wait_for_status(run_id, "waiting")
    before = Runs.list_events(run_id) |> length()

    # A link minted for an earlier run of this conversation names that run.
    stale = %{run | id: run.id - 1}

    assert {:error, :not_waiting} =
             Registry.credential_connected(ctx.account.id, stale, "google", "Dana connected Google.")

    assert length(Runs.list_events(run_id)) == before
    assert Runs.get_run!(run_id).status == "waiting"
  end

  test "without a sign-in the run parks with a link, and resumes once they connect", ctx do
    call_gmail(2)
    run_id = start(ctx, origin("U1"))

    assert_receive {:waiting_for_user, %{question: question}}, 5_000
    assert question =~ ~r"Connect Google: https://norns.test/s/[2-9a-zA-Z]{10}$"
    refute_received {:tool_task, %{tool_name: "gmail_search"}}

    run = wait_for_status(run_id, "waiting")
    waiting = Enum.find(Runs.list_events(run_id), &(&1.event_type == "waiting_for_user"))
    assert waiting.payload["credential"] == "google"

    # Clicking the link: the callback stores the grant and answers the park.
    [_, token] = Regex.run(~r{/s/(\S+)}, question)
    {:ok, link, provider, _} = OAuth.verify_link(token)
    assert link["r"] == run_id

    state =
      OAuth.authorize_url(link, provider)
      |> URI.parse()
      |> Map.get(:query)
      |> URI.decode_query()
      |> Map.fetch!("state")

    {:ok, _grant, _} = OAuth.complete(state, "good")

    # An unrelated app doesn't answer it.
    assert {:error, :not_waiting} =
             Registry.credential_connected(ctx.account.id, run, "github", "x")

    assert :ok =
             Registry.credential_connected(
               ctx.account.id,
               run,
               "google",
               "Dana connected Google."
             )

    run = await(run_id)

    result =
      Enum.find(
        Runs.list_events(run.id),
        &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "t1")
      )

    assert result.payload["name"] == "gmail_search"
    assert result.payload["content"] == "Dana connected Google."

    assert_received {:tool_task,
                     %{tool_name: "gmail_search", credentials: %{"gmail" => "nst_" <> _}}}
  end

  test "a run acting for no person gets an error result, not a link", ctx do
    call_gmail()
    run = await(start(ctx, %{"kind" => "api", "api_key" => "k"}))

    result =
      Enum.find(
        Runs.list_events(run.id),
        &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "t1")
      )

    assert result.payload["is_error"]
    assert result.payload["content"] =~ "isn't acting for a person"
    refute_received {:tool_task, %{tool_name: "gmail_search"}}
  end
end
