defmodule Norns.Subagents.ToolPolicy do
  @moduledoc """
  Per-subagent selection of worker-provided tools.

  Parsed from a subagent's `model_config` under the `"tools"` key:

      {
        "tools": {
          "mode": "allowlist",
          "allowed_tools": ["post_to_slack", "get_call_count"]
        }
      }

  Modes:

    * `:open` — the subagent is offered every tool registered in the account (the
      default, and the behaviour before this policy existed)
    * `:allowlist` — the subagent is offered only the tools named in
      `allowed_tools`

  `mode` and `allowed_tools` govern worker-provided tools and the subagent's
  own. Built-ins (`wait`, `ask_human`, `launch_agent`, `list_agents`,
  `inspect_run`, `history_describe`, `history_search`,
  `history_query`, `schedule`, `list_schedules`, `cancel_schedule`) are orchestrator semantics and are never
  selected by the allowlist; they have a separate `builtins` list instead,
  naming the ones the subagent is offered:

      {
        "tools": {
          "builtins": ["list_agents", "launch_agent"]
        }
      }

  In `:allowlist` mode, `packs` allows every tool a worker put in one of the
  named packs (`Norns.Tools.Tool.pack`), alongside `allowed_tools`:

      {
        "tools": {
          "mode": "allowlist",
          "packs": ["coding"],
          "allowed_tools": ["send_signal"]
        }
      }

  `credentials` names the credentials (`Norns.Credentials`) its tool calls
  get stand-ins for. It allows no tools; it only says which secrets the
  tools it does call may use through the gateway:

      {
        "tools": {
          "credentials": ["github"]
        }
      }

  `load` set to `"on_demand"` sends the model only the names of its
  worker tools, and a `find_tools` built-in to load the definitions it
  needs (`Norns.Tools.OnDemand`). Built-ins, and the tools or packs named
  in `always_loaded`, are always sent in full. It changes what the model
  is shown, not what it may call:

      {
        "tools": {
          "load": "on_demand",
          "always_loaded": ["now", "messaging"]
        }
      }

  `load` set to `"code"` offers a `run_code` tool in place of the worker
  tools: the model writes a short Python program that calls them as
  functions (`Norns.Tools.Code`). `"code": true` adds `run_code` beside the
  tools instead. Built-ins and `always_loaded` are offered as tools either
  way:

      {
        "tools": {
          "load": "code",
          "always_loaded": ["messaging"]
        }
      }

  `settings` carries per-pack configuration, keyed by pack. Each call to a
  tool in that pack is sent its pack's settings (the task's `settings`), so
  a shared tool worker can scope itself per subagent: which repos, which
  teams. They are set by the definition, never by the model, and allow no
  tools by themselves:

      {
        "tools": {
          "packs": ["github"],
          "settings": {"github": {"repos": ["nornscode/*"]}}
        }
      }

  A pack is resolved each time tools are offered and each time a call is
  authorized, so a tool the worker adds to the pack later is allowed without
  changing the subagent.

  Leaving `builtins` out offers all of them except the opt-in ones
  (`Norns.Tools.Builtins.opt_in_names/0`: `ask_agent`), which a subagent
  gets only by naming them; `[]` withholds all of them. An
  subagent that answers in a shared conversation should not `wait`, and one a
  waiting parent calls should not `ask_human` — the definition says so here
  rather than a worker stripping the tools before the model sees them.
  `launch_agent` and `list_agents` additionally answer to
  `Norns.Subagents.SubagentPolicy` when offered.

  The policy is enforced twice: the allowlist filters which tools are
  advertised to the LLM, and dispatch rejects a call to a tool outside it —
  a model can name a tool it was never offered, or the allowlist can change
  mid-conversation. Denials are audited as `tool_call_denied` events; allowed
  calls are not, since `llm_request` already records the offered tool names
  and tool calls are the hot path.

  Defaults are deliberately permissive so that adding the policy doesn't
  change behaviour for subagents that don't configure it, with one
  exception: a subagent of an Agent served by shared workers
  (`workers: "shared"`) is always in `:allowlist` mode. Shared workers
  serve every opted-in Agent, so "every tool they serve" can include tools
  (a mail pack acting on the caller's sign-in) its author never chose.
  Such a subagent gets the worker tools its definition names, by name or
  pack, and none otherwise; `"mode": "open"` is ignored there.
  """

  alias Norns.Tools.Builtins

  defstruct mode: :open, allowed_tools: [], packs: [], builtins: :all, credentials: [], load: :all, always_loaded: [], settings: %{}, code: false

  @type mode :: :open | :allowlist

  @type t :: %__MODULE__{
          mode: mode(),
          allowed_tools: [String.t()],
          packs: [String.t()],
          builtins: :all | [String.t()],
          credentials: [String.t()],
          load: :all | :on_demand | :code,
          code: boolean(),
          always_loaded: [String.t()],
          settings: %{optional(String.t()) => map()}
        }

  @doc """
  The policy for `subagent`: its `model_config` read with `from_config/2`,
  in `:allowlist` mode when its Agent is served by shared workers.
  """
  @spec for_subagent(map()) :: t()
  def for_subagent(%{model_config: config, agent_id: agent_id}) do
    from_config(config, shared_workers: Norns.Agents.shared_workers?(agent_id))
  end

  @doc """
  Parse a policy out of a subagent's `model_config`. Unknown values fall
  back to the permissive default. `shared_workers: true` (its Agent is
  served by shared workers) forces `:allowlist` mode.
  """
  @spec from_config(map() | nil, keyword()) :: t()
  def from_config(config, opts \\ []) do
    policy = parse(config)
    if Keyword.get(opts, :shared_workers, false), do: %{policy | mode: :allowlist}, else: policy
  end

  defp parse(config) when is_map(config) do
    case Map.get(config, "tools") do
      settings when is_map(settings) ->
        %__MODULE__{
          mode: parse_mode(Map.get(settings, "mode")),
          allowed_tools: parse_allowed(Map.get(settings, "allowed_tools")),
          packs: parse_allowed(Map.get(settings, "packs")),
          builtins: parse_builtins(Map.get(settings, "builtins")),
          credentials: parse_allowed(Map.get(settings, "credentials")),
          load: parse_load(Map.get(settings, "load")),
          always_loaded: parse_allowed(Map.get(settings, "always_loaded")),
          settings: parse_settings(Map.get(settings, "settings")),
          code: Map.get(settings, "code") == true
        }

      _ ->
        %__MODULE__{}
    end
  end

  defp parse(_), do: %__MODULE__{}

  @doc """
  Whether this subagent may call `tool_name`, which a worker put in `pack`
  (nil: no pack, or not known).

  A built-in's name answers to `builtins`, anything else to the allowlist:
  its name in `allowed_tools`, or its pack in `packs`.
  Returns `:ok`, or `{:error, reason}` with a stable code suitable for the
  audit event: `"builtin_withheld"` or `"not_allowlisted"`.
  """
  @spec authorize(t(), String.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def authorize(%__MODULE__{} = policy, tool_name, pack \\ nil) do
    if Builtins.builtin?(tool_name),
      do: authorize_builtin(policy, tool_name),
      else: authorize_regular(policy, tool_name, pack)
  end

  defp authorize_builtin(%__MODULE__{builtins: :all}, name) do
    if name in Builtins.opt_in_names(), do: {:error, "builtin_withheld"}, else: :ok
  end

  defp authorize_builtin(%__MODULE__{builtins: offered}, name) do
    if name in offered, do: :ok, else: {:error, "builtin_withheld"}
  end

  defp authorize_regular(%__MODULE__{mode: :open}, _tool_name, _pack), do: :ok

  defp authorize_regular(%__MODULE__{mode: :allowlist} = policy, tool_name, pack) do
    if tool_name in policy.allowed_tools or (pack != nil and pack in policy.packs),
      do: :ok,
      else: {:error, "not_allowlisted"}
  end

  @doc "Filter a tool list down to those the policy allows. Accepts `Norns.Tools.Tool` structs or map-shaped tool defs."
  @spec filter(t(), [Norns.Tools.Tool.t() | map()]) :: [Norns.Tools.Tool.t() | map()]
  def filter(%__MODULE__{mode: :open, builtins: :all}, tools) do
    opt_in = Builtins.opt_in_names()
    Enum.reject(tools, &(tool_name(&1) in opt_in))
  end

  def filter(%__MODULE__{} = policy, tools) do
    Enum.filter(tools, fn tool -> authorize(policy, tool_name(tool), tool_pack(tool)) == :ok end)
  end

  @doc "The settings a call to a tool in `pack` is sent: that pack's, or `%{}`."
  @spec settings_for(t(), String.t() | nil) :: map()
  def settings_for(%__MODULE__{}, nil), do: %{}
  def settings_for(%__MODULE__{settings: settings}, pack), do: Map.get(settings, pack, %{})

  @doc "Whether the policy allows any pack, so a caller authorizing by name must find each tool's pack first."
  @spec uses_packs?(t()) :: boolean()
  def uses_packs?(%__MODULE__{mode: :allowlist, packs: [_ | _]}), do: true
  def uses_packs?(%__MODULE__{}), do: false

  defp tool_pack(%{pack: pack}), do: pack
  defp tool_pack(%{"pack" => pack}), do: pack
  defp tool_pack(_), do: nil

  defp tool_name(%{name: name}), do: name
  defp tool_name(%{"name" => name}), do: name
  defp tool_name(_), do: nil

  defp parse_mode("allowlist"), do: :allowlist
  defp parse_mode(_), do: :open

  defp parse_load("on_demand"), do: :on_demand
  defp parse_load("code"), do: :code
  defp parse_load(_), do: :all

  # Only object values keyed by a pack name count; anything else is dropped.
  defp parse_settings(settings) when is_map(settings) do
    for {pack, value} <- settings, is_binary(pack) and is_map(value), into: %{}, do: {pack, value}
  end

  defp parse_settings(_), do: %{}

  defp parse_allowed(names) when is_list(names), do: Enum.filter(names, &is_binary/1)
  defp parse_allowed(_), do: []

  # Unknown names are dropped rather than rejected, like the rest of the
  # policy: a typo withholds a built-in, it never grants a new one.
  defp parse_builtins(names) when is_list(names), do: Enum.filter(names, &Builtins.builtin?/1)
  defp parse_builtins(_), do: :all
end
