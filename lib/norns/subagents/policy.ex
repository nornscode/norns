defmodule Norns.Subagents.Policy do
  @moduledoc """
  The pre-dispatch policy hook: every check a tool call must pass before
  core runs a built-in or sends the call to a worker, and the same checks
  applied to the list of tools a model is offered.

  The checks, in order:

    1. `Norns.Subagents.ToolPolicy` (`"tools"`): the subagent's allowlist,
       packs and built-ins.
    2. `Norns.Subagents.CallerPolicy` (`"caller"`): rules on who the run
       acts for and where the request came from.

  The first refusal wins; its policy name and reason go in the
  `tool_call_denied` event. A new rule-based check belongs here as a third
  entry, not as another special case in `Norns.Subagents.Process`.
  """

  alias Norns.Subagents.{CallerPolicy, SubagentDef, ToolPolicy}

  @type ctx :: %{optional(:caller) => map() | nil, optional(:pack) => String.t() | nil}

  @doc """
  Whether the run may call `tool_name`. `ctx` carries the run's `:caller`
  and the tool's `:pack` (nil when unknown).
  """
  @spec authorize(SubagentDef.t(), String.t(), ctx()) :: :ok | {:error, String.t(), String.t()}
  def authorize(%SubagentDef{} = def, tool_name, ctx \\ %{}) do
    with {:tools, :ok} <- {:tools, ToolPolicy.authorize(def.tool_policy, tool_name, ctx[:pack])},
         {:caller, :ok} <-
           {:caller, CallerPolicy.authorize(def.caller_policy, ctx[:caller], tool_name)} do
      :ok
    else
      {policy, {:error, reason}} -> {:error, to_string(policy), reason}
    end
  end

  @doc """
  The tools the caller's run may be offered, out of `tools` (which the
  catalog has already narrowed by `ToolPolicy`).
  """
  @spec filter_for_caller(SubagentDef.t(), map() | nil, list()) :: list()
  def filter_for_caller(%SubagentDef{} = def, caller, tools),
    do: CallerPolicy.filter(def.caller_policy, caller, tools)
end
