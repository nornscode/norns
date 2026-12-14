defmodule Norns.TestWorker.LLM do
  @moduledoc """
  The scripted provider `Norns.TestWorker` calls instead of a real one.

  This is a worker's provider call, so it lives with the worker. The
  orchestrator has no LLM client and no provider adapter: it dispatches an
  `llm` task and a connected worker decides what to do with it.

  Script responses before starting an agent:

      Norns.TestWorker.LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "Hello!"}], stop_reason: "end_turn"},
      ])

  Or for tool-use flows:

      Norns.TestWorker.LLM.set_responses([
        %{content: [%{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "elixir"}}], stop_reason: "tool_use"},
        %{content: [%{"type" => "text", "text" => "Here are the results."}], stop_reason: "end_turn"},
      ])
  """

  @doc "Set the scripted responses for the current test. Responses are consumed in order."
  def set_responses(responses) when is_list(responses) do
    # Store in an ETS table so GenServer processes can access them
    ensure_table()
    :ets.insert(__MODULE__, {:responses, responses})
    :ets.insert(__MODULE__, {:calls, []})
    :ok
  end

  @doc "Return recorded chat calls."
  def calls do
    ensure_table()

    case :ets.lookup(__MODULE__, :calls) do
      [{:calls, calls}] -> Enum.reverse(calls)
      _ -> []
    end
  end

  @doc "Get and consume the next scripted response."
  def next_response do
    ensure_table()

    case :ets.lookup(__MODULE__, :responses) do
      [{:responses, [next | rest]}] ->
        :ets.insert(__MODULE__, {:responses, rest})
        next

      _ ->
        %{
          content: [%{"type" => "text", "text" => "No more scripted responses"}],
          stop_reason: "end_turn",
          usage: %{input_tokens: 0, output_tokens: 0}
        }
    end
  end

  
  def chat(api_key, model, system_prompt, messages, opts \\ []) do
    record_call(%{api_key: api_key, model: model, system_prompt: system_prompt, messages: messages, opts: opts})

    # Script `{:error, reason}` to make the provider call fail: a worker has
    # to handle that, so the test worker must be able to meet it.
    case next_response() do
      {:error, reason} -> {:error, reason}
      # Script `{:hold, test_pid}` to keep the call open until the test sends
      # `{:release, response}` to the pid it is told about (`{:llm_held, pid}`).
      {:hold, test_pid} ->
        send(test_pid, {:llm_held, self()})

        receive do
          {:release, response} -> {:ok, Map.put_new(response, :usage, %{input_tokens: 10, output_tokens: 20})}
        after
          10_000 -> {:error, "never released"}
        end

      response -> {:ok, Map.put_new(response, :usage, %{input_tokens: 10, output_tokens: 20})}
    end
  end

  defp ensure_table do
    case :ets.info(__MODULE__) do
      :undefined ->
        :ets.new(__MODULE__, [:named_table, :public, :set])

      _ ->
        :ok
    end
  end

  defp record_call(call) do
    ensure_table()

    calls =
      case :ets.lookup(__MODULE__, :calls) do
        [{:calls, existing}] -> existing
        _ -> []
      end

    :ets.insert(__MODULE__, {:calls, [call | calls]})
  end
end
