defmodule Norns.Subagents.CallerPolicy do
  @moduledoc """
  Per-caller tool rules: which tools a run may use, given who it is acting
  for (`Norns.Runs.Caller`) and whether the request came through a shared
  channel.

  Parsed from a subagent's `model_config` under the `"tools"` key, beside
  the allowlist (`Norns.Subagents.ToolPolicy`):

      {
        "tools": {
          "owners": ["person:slack-acme:U123"],
          "caller_rules": [
            {"tools": ["gmail_*", "calendar_*"], "callers": ["owner", "trigger"], "shared": false}
          ]
        }
      }

  The rule above is the one a personal assistant needs: tools that act as
  one person are off in shared channels and for anyone but their owner (or a
  trigger the owner set up).

  A rule applies to a tool when one of its `tools` patterns names it: an
  exact name, or a prefix ending in `*` (`"*"` alone is every tool). Every
  rule that applies must allow the call:

    * `callers` — who may use the tools; leaving it out allows anyone. Each
      entry is `"owner"` (a caller listed in `owners`), a kind (`"person"`,
      `"agent"`, `"trigger"`, `"api"`), or one caller as `"<kind>:<id>"`,
      e.g. `"api:pls-web"` or `"person:slack-acme:U123"`.
    * `shared` — `false` turns the tools off when the request came through
      a shared channel (anything but a DM), whoever sent it. Default `true`.

  Rules match the run's principal: the caller it acts for, followed through
  launches, so a sub-agent working on a colleague's request is held to the
  colleague's rules, not its parent's. A run with no caller (from before
  callers were kept) matches no `callers` entry, so a rule with `callers`
  withholds its tools there.

  Enforced like the allowlist: matching tools are left out of what the
  model is offered, and a call to one is refused at dispatch with a
  `tool_call_denied` event (reason `"caller_not_allowed"` or
  `"shared_channel"`). Malformed rules are dropped, never widened.
  """

  alias Norns.Runs.Caller

  defstruct owners: [], rules: []

  @type rule :: %{tools: [String.t()], callers: :any | [String.t()], shared: boolean()}
  @type t :: %__MODULE__{owners: [String.t()], rules: [rule()]}

  @doc "Parse the rules out of a subagent's `model_config`."
  @spec from_config(map() | nil) :: t()
  def from_config(%{"tools" => %{} = settings}) do
    %__MODULE__{
      owners: strings(Map.get(settings, "owners")),
      rules: settings |> Map.get("caller_rules") |> List.wrap() |> Enum.flat_map(&parse_rule/1)
    }
  end

  def from_config(_), do: %__MODULE__{}

  @doc "Whether the policy has any rules, so callers can skip it."
  def active?(%__MODULE__{rules: rules}), do: rules != []

  @doc "Whether `caller`'s run may use `tool_name`: `:ok` or `{:error, reason}`."
  @spec authorize(t(), map() | nil, String.t()) :: :ok | {:error, String.t()}
  def authorize(%__MODULE__{rules: []}, _caller, _tool_name), do: :ok

  def authorize(%__MODULE__{} = policy, caller, tool_name) do
    principal = Caller.principal(caller)
    shared? = principal["shared"] == true

    Enum.reduce_while(policy.rules, :ok, fn rule, :ok ->
      cond do
        not applies?(rule, tool_name) ->
          {:cont, :ok}

        not caller_allowed?(rule.callers, principal, policy.owners) ->
          {:halt, {:error, "caller_not_allowed"}}

        shared? and rule.shared == false ->
          {:halt, {:error, "shared_channel"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  @doc "The tools (structs or maps) that `caller`'s run may use."
  @spec filter(t(), map() | nil, list()) :: list()
  def filter(%__MODULE__{rules: []}, _caller, tools), do: tools

  def filter(%__MODULE__{} = policy, caller, tools) do
    Enum.filter(tools, fn tool -> authorize(policy, caller, tool_name(tool)) == :ok end)
  end

  @doc "Whether `caller` is one of the policy's owners."
  def owner?(%__MODULE__{owners: owners}, caller), do: ref(Caller.principal(caller)) in owners

  defp applies?(rule, name) when is_binary(name), do: Enum.any?(rule.tools, &matches?(&1, name))
  defp applies?(_rule, _name), do: false

  defp matches?("*", _name), do: true

  defp matches?(pattern, name) do
    if String.ends_with?(pattern, "*"),
      do: String.starts_with?(name, String.trim_trailing(pattern, "*")),
      else: pattern == name
  end

  defp caller_allowed?(:any, _principal, _owners), do: true

  defp caller_allowed?(entries, principal, owners) do
    me = ref(principal)

    Enum.any?(entries, fn
      "owner" -> me != nil and me in owners
      kind when kind in ["person", "agent", "trigger", "api"] -> principal["kind"] == kind
      exact -> me != nil and exact == me
    end)
  end

  defp ref(%{"kind" => kind, "id" => id}) when is_binary(id), do: "#{kind}:#{id}"
  defp ref(_), do: nil

  defp parse_rule(%{"tools" => tools} = rule) do
    case strings(tools) do
      [] ->
        []

      patterns ->
        callers =
          case Map.get(rule, "callers") do
            nil -> :any
            list when is_list(list) -> strings(list)
            # Anything else is a typo; it must not open the tools to all.
            _ -> []
          end

        [%{tools: patterns, callers: callers, shared: Map.get(rule, "shared", true) == true}]
    end
  end

  defp parse_rule(_), do: []

  defp strings(list) when is_list(list), do: Enum.filter(list, &(is_binary(&1) and &1 != ""))
  defp strings(_), do: []

  defp tool_name(%{name: name}), do: name
  defp tool_name(%{"name" => name}), do: name
  defp tool_name(_), do: nil
end
