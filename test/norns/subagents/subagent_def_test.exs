defmodule Norns.Subagents.SubagentDefTest do
  use Norns.DataCase, async: true

  alias Norns.Subagents.SubagentDef
  alias Norns.Tools.Tool

  describe "new/1" do
    test "builds a valid definition with documented defaults" do
      assert {:ok, subagent_def} =
               SubagentDef.new(%{
                 "model" => "claude-sonnet-4-20250514",
                 "system_prompt" => "You are helpful."
               })

      assert subagent_def.model == "claude-sonnet-4-20250514"
      assert subagent_def.system_prompt == "You are helpful."
      assert subagent_def.context_strategy == :sliding_window
      assert subagent_def.context_window == 20
      assert subagent_def.checkpoint_policy == :on_tool_call
      assert subagent_def.max_steps == 50
      assert subagent_def.on_failure == :stop
      assert subagent_def.tools == []
    end

    test "parses context_policy with a default keep" do
      assert {:ok, subagent_def} =
               SubagentDef.new(%{"model" => "m", "system_prompt" => "p", "context_policy" => %{"compact_at" => 100_000}})

      assert subagent_def.context_policy == %{compact_at: 100_000, keep: 20}

      assert {:ok, %{context_policy: nil}} = SubagentDef.new(%{"model" => "m", "system_prompt" => "p"})

      assert {:error, %{code: "invalid_field", field: "context_policy"}} =
               SubagentDef.new(%{"model" => "m", "system_prompt" => "p", "context_policy" => %{"keep" => 5}})

      assert {:error, %{code: "invalid_field", field: "context_policy"}} =
               SubagentDef.new(%{"model" => "m", "system_prompt" => "p", "context_policy" => "big"})
    end

    test "returns stable error details for missing required fields" do
      assert {:error, %{code: "missing_required_field", field: "model", message: "model is required"}} =
               SubagentDef.new(%{"system_prompt" => "You are helpful."})
    end

    test "returns explicit version compatibility errors" do
      assert {:error,
              %{
                code: "unsupported_version",
                field: "version",
                message: "agent definition version 2 is not supported"
              }} =
               SubagentDef.new(%{
                 "version" => 2,
                 "model" => "claude-sonnet-4-20250514",
                 "system_prompt" => "You are helpful."
               })
    end

    test "accepts explicit tools lists" do
      tool = %Tool{name: "echo", description: "Echo", input_schema: %{}}

      assert {:ok, subagent_def} =
               SubagentDef.new(%{
                 "model" => "claude-sonnet-4-20250514",
                 "system_prompt" => "You are helpful.",
                 "tools" => [tool]
               })

      assert subagent_def.tools == [tool]
    end
  end

  describe "from_agent/2" do
    test "builds AgentDef from Agent schema" do
      account = create_account()
      subagent = create_subagent(account, %{model: "claude-sonnet-4-20250514", max_steps: 25})

      subagent_def = SubagentDef.from_subagent(subagent)

      assert subagent_def.model == "claude-sonnet-4-20250514"
      assert subagent_def.system_prompt == subagent.system_prompt
      assert subagent_def.max_steps == 25
      assert subagent_def.checkpoint_policy == :on_tool_call
      assert subagent_def.on_failure == :stop
      assert subagent_def.tools == []
    end

    test "includes raw tool structs" do
      account = create_account()
      subagent = create_subagent(account)

      tool = %Tool{name: "echo", description: "Echo", input_schema: %{}}
      subagent_def = SubagentDef.from_subagent(subagent, tools: [tool])

      assert length(subagent_def.tools) == 1
      assert hd(subagent_def.tools).name == "echo"
    end

    test "reads checkpoint_policy from model_config" do
      account = create_account()
      subagent = create_subagent(account, %{model_config: %{"checkpoint_policy" => "every_step"}})

      subagent_def = SubagentDef.from_subagent(subagent)
      assert subagent_def.checkpoint_policy == :every_step
    end

    test "reads on_failure from model_config" do
      account = create_account()
      subagent = create_subagent(account, %{model_config: %{"on_failure" => "retry_last_step"}})

      subagent_def = SubagentDef.from_subagent(subagent)
      assert subagent_def.on_failure == :retry_last_step
    end

    test "reads context defaults from model_config" do
      account = create_account()

      subagent =
        create_subagent(account, %{
          model_config: %{
            "context_strategy" => "none",
            "context_window" => "12"
          }
        })

      subagent_def = SubagentDef.from_subagent(subagent)
      assert subagent_def.context_strategy == :none
      assert subagent_def.context_window == 12
    end
  end

  describe "max_tokens" do
    test "comes from model_config, and is left to the worker when absent" do
      subagent = %Norns.Subagents.Subagent{model: "claude-sonnet-5", system_prompt: "hi", max_steps: 10}

      assert SubagentDef.from_subagent(%{subagent | model_config: %{"max_tokens" => 32_000}}).max_tokens == 32_000
      assert SubagentDef.from_subagent(%{subagent | model_config: %{}}).max_tokens == nil
      # A nonsense value is ignored rather than breaking the subagent.
      assert SubagentDef.from_subagent(%{subagent | model_config: %{"max_tokens" => "lots"}}).max_tokens == nil
    end

    test "a definition rejects a nonsense value outright" do
      base = %{"model" => "claude-sonnet-5", "system_prompt" => "hi"}
      assert {:ok, %{max_tokens: 8192}} = SubagentDef.new(Map.put(base, "max_tokens", 8192))
      assert {:ok, %{max_tokens: nil}} = SubagentDef.new(base)
      assert {:error, %{field: "max_tokens"}} = SubagentDef.new(Map.put(base, "max_tokens", 0))
    end
  end

  describe "input policy" do
    alias Norns.Subagents.SubagentDef

    test "queue with no window by default; steer and interrupt default to 1500 ms" do
      subagent = %Norns.Subagents.Subagent{model: "m", system_prompt: "p", model_config: %{}}
      assert %{input_policy: :queue, debounce_ms: 0} = SubagentDef.from_subagent(subagent)

      steer = %{subagent | model_config: %{"input_policy" => "steer"}}
      assert %{input_policy: :steer, debounce_ms: 1500} = SubagentDef.from_subagent(steer)

      tuned = %{subagent | model_config: %{"input_policy" => "interrupt", "debounce_ms" => 0}}
      assert %{input_policy: :interrupt, debounce_ms: 0} = SubagentDef.from_subagent(tuned)

      assert %{input_policy: :queue} = SubagentDef.from_subagent(%{subagent | model_config: %{"input_policy" => "??"}})
    end
  end
end
