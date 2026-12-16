defmodule Norns.Subagents.SubagentDef do
  @moduledoc """
  Declarative subagent definition. Configures model, tools, checkpoint policy,
  and failure recovery for a subagent process.
  """

  @enforce_keys [:model, :system_prompt]
  defstruct [
    :model,
    :system_prompt,
    context_strategy: :sliding_window,
    context_window: 20,
    context_policy: nil,
    max_tokens: nil,
    tools: [],
    checkpoint_policy: :on_tool_call,
    max_steps: 50,
    on_failure: :stop,
    subagents: %Norns.Subagents.SubagentPolicy{},
    subagent_conversation: :per_launch,
    tool_policy: %Norns.Subagents.ToolPolicy{},
    caller_policy: %Norns.Subagents.CallerPolicy{},
    input_policy: :queue,
    debounce_ms: 0
  ]

  @type context_strategy :: :sliding_window | :none
  @typedoc "Compact the history into a summary once an LLM response reports `compact_at` input tokens, keeping the last `keep` messages."
  @type context_policy :: nil | %{compact_at: pos_integer(), keep: pos_integer()}
  @type checkpoint_policy :: :every_step | :on_tool_call | :manual
  @type failure_policy :: :stop | :retry_last_step
  @typedoc """
  What a person's message does when it lands on a conversation that is
  already working: `:queue` waits its turn (taken in as an interjection, or
  refused as busy), `:steer` supersedes the run under way with a new one that
  answers everything unanswered, `:interrupt` supersedes it and starts
  nothing. See `Norns.Subagents.Process`.
  """
  @type input_policy :: :queue | :steer | :interrupt

  @type t :: %__MODULE__{
          model: String.t(),
          system_prompt: String.t(),
          context_strategy: context_strategy(),
          context_window: pos_integer(),
          context_policy: context_policy(),
          max_tokens: nil | pos_integer(),
          tools: [Norns.Tools.Tool.t()],
          checkpoint_policy: checkpoint_policy(),
          max_steps: pos_integer(),
          on_failure: failure_policy(),
          subagents: Norns.Subagents.SubagentPolicy.t(),
          subagent_conversation: Norns.Subagents.SubagentConversation.t(),
          tool_policy: Norns.Subagents.ToolPolicy.t(),
          caller_policy: Norns.Subagents.CallerPolicy.t(),
          input_policy: input_policy(),
          debounce_ms: non_neg_integer()
        }

  @current_version 1
  @defaults %{
    "context_strategy" => :sliding_window,
    "context_window" => 20,
    "tools" => [],
    "checkpoint_policy" => :on_tool_call,
    "max_steps" => 50,
    "on_failure" => :stop
  }

  @doc "Validate and build a SubagentDef from a map-shaped external definition."
  def new(attrs) when is_map(attrs) do
    with :ok <- validate_version(Map.get(attrs, "version", @current_version)),
         {:ok, model} <- fetch_required_string(attrs, "model"),
         {:ok, system_prompt} <- fetch_required_string(attrs, "system_prompt"),
         {:ok, context_strategy} <-
           parse_enum(attrs, "context_strategy", %{
             "sliding_window" => :sliding_window,
             "none" => :none
           }),
         {:ok, checkpoint_policy} <-
           parse_enum(attrs, "checkpoint_policy", %{
             "every_step" => :every_step,
             "on_tool_call" => :on_tool_call,
             "manual" => :manual
           }),
         {:ok, on_failure} <-
           parse_enum(attrs, "on_failure", %{
             "stop" => :stop,
             "retry_last_step" => :retry_last_step
           }),
         {:ok, context_window} <- parse_positive_integer(attrs, "context_window"),
         {:ok, context_policy} <- parse_context_policy(attrs),
         {:ok, max_steps} <- parse_positive_integer(attrs, "max_steps"),
         {:ok, max_tokens} <- parse_max_tokens(attrs),
         {:ok, tools} <- parse_tools(attrs) do
      {:ok,
       %__MODULE__{
         model: model,
         system_prompt: system_prompt,
         context_strategy: context_strategy,
         context_window: context_window,
         context_policy: context_policy,
         max_tokens: max_tokens,
         tools: tools,
         checkpoint_policy: checkpoint_policy,
         max_steps: max_steps,
         on_failure: on_failure
       }}
    end
  end

  @doc "Build a SubagentDef from a Subagent schema record and optional tool modules."
  def from_subagent(%Norns.Subagents.Subagent{} = subagent, opts \\ []) do
    tool_modules = Keyword.get(opts, :tool_modules, [])
    extra_tools = Keyword.get(opts, :tools, [])
    config = subagent.model_config || %{}

    module_tools = Enum.map(tool_modules, fn mod -> mod.__tool__() end)

    %__MODULE__{
      model: subagent.model,
      system_prompt: subagent.system_prompt,
      context_strategy: parse_context_strategy(config),
      context_window: parse_context_window(config),
      context_policy: lenient_context_policy(config),
      max_tokens: lenient_max_tokens(config),
      tools: module_tools ++ extra_tools,
      max_steps: subagent.max_steps || 50,
      checkpoint_policy: parse_checkpoint_policy(config),
      on_failure: parse_failure_policy(config),
      subagents: Norns.Subagents.SubagentPolicy.from_config(config),
      subagent_conversation: Norns.Subagents.SubagentConversation.from_config(config),
      tool_policy: Norns.Subagents.ToolPolicy.from_config(config),
      caller_policy: Norns.Subagents.CallerPolicy.from_config(config),
      input_policy: parse_input_policy(config),
      debounce_ms: parse_debounce_ms(config)
    }
  end

  @input_policies %{"queue" => :queue, "steer" => :steer, "interrupt" => :interrupt}
  @default_debounce_ms 1500
  @max_debounce_ms 10_000

  @doc "The input policy named by `value`, or nil when it names none."
  def input_policy(value) when is_atom(value) and value in [:queue, :steer, :interrupt], do: value
  def input_policy(value) when is_binary(value), do: Map.get(@input_policies, value)
  def input_policy(_value), do: nil

  @doc "The input policy names `model_config` accepts."
  def input_policies, do: @input_policies |> Map.keys() |> Enum.sort()

  @doc "The longest debounce window `model_config` accepts, in ms."
  def max_debounce_ms, do: @max_debounce_ms

  defp parse_input_policy(config), do: input_policy(Map.get(config, "input_policy")) || :queue

  defp parse_debounce_ms(config), do: debounce_ms(config, parse_input_policy(config))

  @doc """
  The debounce window for a message under `policy`, given the subagent's
  `model_config`: its `debounce_ms` when set, else #{@default_debounce_ms} ms
  under steer and interrupt and none under queue, which keeps today's
  behaviour exactly unless told otherwise.
  """
  def debounce_ms(config, policy) do
    case Map.get(config, "debounce_ms") do
      ms when is_integer(ms) and ms >= 0 -> min(ms, @max_debounce_ms)
      _ when policy in [:steer, :interrupt] -> @default_debounce_ms
      _ -> 0
    end
  end

  defp parse_context_strategy(%{"context_strategy" => "none"}), do: :none
  defp parse_context_strategy(_), do: :sliding_window

  defp parse_context_window(%{"context_window" => value}) when is_integer(value) and value > 0,
    do: value

  defp parse_context_window(%{"context_window" => value}) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> 20
    end
  end

  defp parse_context_window(_), do: 20

  @default_keep 20

  # Strict form, for definitions submitted through `new/1`.
  @doc false
  # The cap on one response. nil leaves it to the worker, which knows its
  # provider's limits; a turn that hits the cap is truncated, not failed.
  def parse_max_tokens(%{"max_tokens" => nil}), do: {:ok, nil}

  def parse_max_tokens(%{"max_tokens" => value}) when is_integer(value) and value > 0,
    do: {:ok, value}

  def parse_max_tokens(%{"max_tokens" => _other}),
    do:
      {:error,
       %{
         code: "invalid_field",
         message: "max_tokens must be a positive integer",
         field: "max_tokens"
       }}

  def parse_max_tokens(_attrs), do: {:ok, nil}

  defp lenient_max_tokens(config) do
    case parse_max_tokens(config) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  defp parse_context_policy(%{"context_policy" => nil}), do: {:ok, nil}

  defp parse_context_policy(%{"context_policy" => policy}) when is_map(policy) do
    with {:ok, compact_at} <- policy_integer(policy, "compact_at", nil),
         {:ok, keep} <- policy_integer(policy, "keep", @default_keep) do
      {:ok, %{compact_at: compact_at, keep: keep}}
    end
  end

  defp parse_context_policy(%{"context_policy" => _other}),
    do:
      {:error,
       %{code: "invalid_field", message: "context_policy must be a map", field: "context_policy"}}

  defp parse_context_policy(_attrs), do: {:ok, nil}

  defp policy_integer(policy, key, default) do
    case Map.get(policy, key, default) do
      value when is_integer(value) and value > 0 ->
        {:ok, value}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {parsed, ""} when parsed > 0 ->
            {:ok, parsed}

          _ ->
            {:error,
             %{
               code: "invalid_field",
               message: "context_policy.#{key} must be a positive integer",
               field: "context_policy"
             }}
        end

      _ ->
        {:error,
         %{
           code: "invalid_field",
           message: "context_policy.#{key} must be a positive integer",
           field: "context_policy"
         }}
    end
  end

  # Lenient form for stored config: an unusable policy means no compaction.
  defp lenient_context_policy(config) do
    case parse_context_policy(config) do
      {:ok, policy} -> policy
      {:error, _} -> nil
    end
  end

  defp parse_checkpoint_policy(%{"checkpoint_policy" => "every_step"}), do: :every_step
  defp parse_checkpoint_policy(%{"checkpoint_policy" => "manual"}), do: :manual
  defp parse_checkpoint_policy(_), do: :on_tool_call

  defp parse_failure_policy(%{"on_failure" => "retry_last_step"}), do: :retry_last_step
  defp parse_failure_policy(_), do: :stop

  defp validate_version(@current_version), do: :ok

  defp validate_version(version) when is_integer(version) do
    {:error,
     %{
       code: "unsupported_version",
       message: "agent definition version #{version} is not supported",
       field: "version"
     }}
  end

  defp validate_version(_other) do
    {:error, %{code: "invalid_field", message: "version must be an integer", field: "version"}}
  end

  defp fetch_required_string(attrs, field) do
    case Map.get(attrs, field) do
      value when is_binary(value) and value != "" ->
        {:ok, value}

      nil ->
        {:error, %{code: "missing_required_field", message: "#{field} is required", field: field}}

      _other ->
        {:error,
         %{code: "invalid_field", message: "#{field} must be a non-empty string", field: field}}
    end
  end

  defp parse_enum(attrs, field, allowed) do
    case Map.get(attrs, field) do
      nil ->
        {:ok, Map.fetch!(@defaults, field)}

      value when is_binary(value) ->
        case Map.fetch(allowed, value) do
          {:ok, normalized} ->
            {:ok, normalized}

          :error ->
            {:error,
             %{
               code: "invalid_field",
               message:
                 "#{field} must be one of: #{allowed |> Map.keys() |> Enum.sort() |> Enum.join(", ")}",
               field: field
             }}
        end

      _other ->
        {:error, %{code: "invalid_field", message: "#{field} must be a string", field: field}}
    end
  end

  defp parse_positive_integer(attrs, field) do
    case Map.get(attrs, field) do
      nil ->
        {:ok, Map.fetch!(@defaults, field)}

      value when is_integer(value) and value > 0 ->
        {:ok, value}

      _other ->
        {:error,
         %{code: "invalid_field", message: "#{field} must be a positive integer", field: field}}
    end
  end

  defp parse_tools(%{"tools" => tools}) when is_list(tools), do: {:ok, tools}

  defp parse_tools(%{"tools" => _other}),
    do: {:error, %{code: "invalid_field", message: "tools must be a list", field: "tools"}}

  defp parse_tools(_attrs), do: {:ok, Map.fetch!(@defaults, "tools")}
end
