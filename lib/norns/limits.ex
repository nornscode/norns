defmodule Norns.Limits do
  @moduledoc """
  Limits an operator puts on an account, and the usage they are measured by.

  Self-hosted Norns has no limits: every check passes and usage goes
  nowhere. A hosted operator (Norns Cloud) plugs in a module that
  implements this behaviour:

      config :norns, :limits, MyApp.Limits

  Every callback is optional. Core calls them at these points:

    * `c:check_llm/1` before every LLM call. A refusal fails the run with
      the reason given (a policy error) and pauses its Agent with that
      reason, as a spend cap does.
    * `c:record_usage/1` after every LLM response is logged. Called inside
      the run's process: it must not call back into the run (pausing its
      Agent cancels the run, so do that in another process).
    * `c:check_new_agent/1` before an Agent is created or brought back from
      the archive.
    * `c:retention_days/1` when old runs are pruned (`Norns.Retention`).
  """

  @typedoc "What `check_llm/1` and `record_usage/1` are told about a call."
  @type call :: %{
          required(:account_id) => integer(),
          required(:agent_id) => integer() | nil,
          required(:run_id) => integer(),
          required(:shared_agent) => boolean(),
          optional(:step) => integer(),
          optional(:model) => String.t() | nil,
          optional(:usage) => map(),
          optional(:shared_worker) => boolean(),
          optional(:own_key) => boolean()
        }

  @doc """
  May this call go to a model? `:own_key` says it will go out on the Agent's
  own model key (`Norns.Agents.ModelKeys`), not the operator's.
  `{:refuse, reason, message}` fails the run
  with `reason` (a short snake_case string) and pauses the Agent with it.
  """
  @callback check_llm(call()) :: :ok | {:refuse, String.t(), String.t()}

  @doc """
  A model call was answered. `:usage` holds the token counts as logged,
  `:shared_worker` whether one of the account's shared workers served it on
  the operator's model key, `:own_key` whether it went out on the Agent's
  own key (`Norns.Agents.ModelKeys`; never also `:shared_worker`),
  and `run_id` plus `:step` name the call (a replayed step repeats them).
  """
  @callback record_usage(call()) :: any()

  @doc "May the account have one more live Agent?"
  @callback check_new_agent(account_id :: integer()) :: :ok | {:error, String.t()}

  @doc "How many days of finished runs to keep for the account, or nil to keep all."
  @callback retention_days(account_id :: integer()) :: pos_integer() | nil

  @optional_callbacks check_llm: 1, record_usage: 1, check_new_agent: 1, retention_days: 1

  require Logger

  def check_llm(call), do: dispatch(:check_llm, [call], :ok)

  def record_usage(call), do: dispatch(:record_usage, [call], :ok)

  def check_new_agent(account_id), do: dispatch(:check_new_agent, [account_id], :ok)

  def retention_days(account_id) do
    dispatch(:retention_days, [account_id], Application.get_env(:norns, Norns.Retention, [])[:days])
  end

  defp dispatch(fun, args, default) do
    with mod when not is_nil(mod) <- Application.get_env(:norns, :limits),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)) do
      apply(mod, fun, args)
    else
      _ -> default
    end
  end
end
