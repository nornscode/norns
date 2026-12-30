defmodule Norns.FaultInjection.Script do
  @moduledoc """
  The model's side of a scenario, shared by every incarnation of a worker.

  A list of steps consumed in order, one per `llm_task`. Kept in its own
  process so a worker that dies and reconnects carries on where its
  predecessor stopped. Each step is a neutral LLM result (see `text/1`,
  `tool_calls/1`), `:hold` (take the task, never answer it: the test decides
  what happens next), or a function of the task returning either.

  When the steps run out the model says "script exhausted", which a test
  can look for in a run's output to see that an extra call happened.
  """

  def start(steps \\ []) do
    {:ok, pid} = Agent.start(fn -> steps end)
    pid
  end

  def stop(pid), do: if(Process.alive?(pid), do: Agent.stop(pid), else: :ok)

  def push(pid, steps), do: Agent.update(pid, &(&1 ++ List.wrap(steps)))

  def next(pid, task) do
    step =
      Agent.get_and_update(pid, fn
        [next | rest] -> {next, rest}
        [] -> {text("script exhausted"), []}
      end)

    if is_function(step, 1), do: step.(task), else: step
  end

  def text(text) do
    %{
      "status" => "ok",
      "content" => text,
      "final_output" => text,
      "finish_reason" => "stop",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
    }
  end

  def tool_calls(calls) do
    %{
      "status" => "ok",
      "content" => "",
      "finish_reason" => "tool_call",
      "tool_calls" =>
        Enum.map(calls, fn {id, name, args} ->
          %{"id" => id, "name" => name, "arguments" => args}
        end),
      "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
    }
  end

  def ask(id, question), do: tool_calls([{id, "ask_human", %{"question" => question}}])
end
