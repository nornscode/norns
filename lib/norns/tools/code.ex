defmodule Norns.Tools.Code do
  @moduledoc """
  Code mode: the model writes a short Python program that calls the
  subagent's tools as functions, and the program's return value is one tool
  result. Several dependent calls become one model turn.

  Turned on in the subagent's tool policy (`Norns.Subagents.ToolPolicy`):

    * `"code": true` adds `run_code` beside the subagent's tools.
    * `"load": "code"` offers `run_code` in their place. Built-ins and the
      tools or packs in `always_loaded` are still offered as tools; every
      other allowed worker tool is reachable only from a program.

  The orchestrator runs no code. A worker that serves the `run_code` tool
  (the Python SDK's code worker, on the Monty sandbox) runs the program.
  Each call the program makes to a tool pauses it: the worker answers the
  task `paused` with the calls, and core runs each one as an ordinary tool
  call (policy, caller rules, idempotency key, credentials, dispatch to
  whichever worker serves it), logged as `tool_call` and `tool_result`
  events tagged with `parent_tool_call_id`. When the results are in, core
  sends `run_code` again with the journal of every inner call so far, and
  the worker runs the program from the top, answering each call from the
  journal, until it reaches a call past the end or finishes.

  The journal is read from the log (`Norns.Runs.code_journal/2`), so a run
  resumed after a crash continues a program the same way a live one does.
  An inner call's id is `<run_code id>.<seq>`, so a re-dispatched call gets
  the idempotency key it had the first time.

  This module builds what the model is shown and what the worker is sent.
  The loop itself is in `Norns.Subagents.Process`.
  """

  alias Norns.Subagents.ToolPolicy
  alias Norns.Tools.{Builtins, OnDemand, Tool}

  @name "run_code"
  # Past this many characters of stubs, the description lists names by pack
  # and the program reads signatures with `describe()`.
  @max_stub_chars 12_000
  # Core's backstop on calls per program. The worker enforces its own,
  # smaller limit (`max_calls` below); this one is for a worker that does not.
  @max_inner_calls 50

  @default_limits %{"max_calls" => 20, "max_memory" => 4 * 1024 * 1024, "max_duration_secs" => 5, "max_result_chars" => 16_384}

  @doc "The name of the code tool."
  def name, do: @name

  @doc "The most inner calls one program may make before core fails it."
  def max_inner_calls, do: @max_inner_calls

  @doc "Whether the policy offers `run_code`."
  @spec enabled?(ToolPolicy.t()) :: boolean()
  def enabled?(%ToolPolicy{load: :code}), do: true
  def enabled?(%ToolPolicy{code: true}), do: true
  def enabled?(_), do: false

  @doc """
  The tools a program may call, out of the tools a subagent is allowed:
  worker tools only, without `run_code` itself. Built-ins are offered to the
  model directly and are not callable from a program yet.
  """
  @spec callable([Tool.t()]) :: [Tool.t()]
  def callable(tools) do
    Enum.reject(tools, &(Builtins.builtin?(&1.name) or &1.name in [@name, OnDemand.name()]))
  end

  @doc """
  Shape the tool list for a step. `tools` is what the subagent is allowed;
  `split` is applied to it to pick what else is offered (on-demand loading,
  or nothing). Returns `{offered, deferred}` like `OnDemand.split/3`.

  A worker's own `run_code` definition is always dropped from the list:
  the model sees core's, which lists the subagent's functions.
  """
  @spec shape([Tool.t()], ToolPolicy.t(), ([Tool.t()] -> {[Tool.t()], [Tool.t()]})) :: {[Tool.t()], [Tool.t()]}
  def shape(tools, %ToolPolicy{} = policy, split) do
    tools = Enum.reject(tools, &(&1.name == @name))

    if enabled?(policy) do
      functions = callable(tools)

      {offered, deferred} =
        case policy.load do
          :code -> {Enum.filter(tools, &(Builtins.builtin?(&1.name) or always?(policy, &1))), []}
          _ -> split.(tools)
        end

      {offered ++ [tool(functions)], deferred}
    else
      split.(tools)
    end
  end

  defp always?(%ToolPolicy{always_loaded: always}, tool),
    do: tool.name in always or (Map.get(tool, :pack) != nil and Map.get(tool, :pack) in always)

  @doc "The `run_code` tool, its description listing `functions`."
  @spec tool([Tool.t()]) :: Tool.t()
  def tool(functions) do
    %Tool{
      name: @name,
      description: description(functions),
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "code" => %{
            "type" => "string",
            "description" =>
              "A Python program. Call the functions listed in this tool's description; the value of the last expression is the result."
          }
        },
        "required" => ["code"]
      },
      source: :builtin
    }
  end

  @doc false
  def description(functions) do
    stubs = stubs(functions)

    listing =
      cond do
        functions == [] ->
          "No functions are available right now."

        String.length(stubs) <= @max_stub_chars ->
          "Functions:\n\n```python\n#{stubs}\n```"

        true ->
          "Functions, by pack (call describe(\"<pack or name>\") in a program to get their signatures first):\n" <>
            index(functions)
      end

    """
    Run a short Python program that calls your tools as functions. Use it when later calls \
    depend on earlier results, or when the same call repeats over a list: search, then read \
    what matched; fetch several items and compare them. For a single call, call the tool \
    directly.

    The program runs in a sandbox: a subset of Python with no files, no network and only the \
    standard modules the sandbox provides. Its only way out is the functions below. Call them \
    directly with keyword arguments, one at a time (no await or asyncio); each returns the tool's \
    result (parsed JSON when the tool returns JSON, otherwise text) or raises RuntimeError with \
    the tool's error. print() output comes back to you. The value of the last expression is your \
    result, so end with what you want to read, kept short: return what matters, not everything \
    you fetched. At most 20 calls per program.

    #{listing}\
    """
  end

  defp index(functions) do
    functions
    |> Enum.group_by(&(Map.get(&1, :pack) || "other"))
    |> Enum.sort_by(fn {pack, _} -> {pack == "other", pack} end)
    |> Enum.map_join("\n", fn {pack, tools} -> "#{pack}: " <> Enum.map_join(tools, ", ", & &1.name) end)
  end

  @doc "Python stubs for `functions`, grouped by pack."
  @spec stubs([Tool.t()]) :: String.t()
  def stubs(functions) do
    functions
    |> Enum.group_by(&(Map.get(&1, :pack) || "other"))
    |> Enum.sort_by(fn {pack, _} -> {pack == "other", pack} end)
    |> Enum.map_join("\n\n", fn {pack, tools} ->
      "# #{pack}\n" <> Enum.map_join(tools, "\n\n", &stub/1)
    end)
  end

  @doc "One Python stub: `def name(arg: type, opt: type = None) -> Any:` and the description."
  @spec stub(Tool.t()) :: String.t()
  def stub(%{name: name, description: description} = tool) do
    schema = Map.get(tool, :input_schema) || %{}
    props = Map.get(schema, "properties") || %{}
    required = List.wrap(Map.get(schema, "required"))

    {req, opt} = props |> Enum.sort_by(&elem(&1, 0)) |> Enum.split_with(fn {k, _} -> k in required end)

    args =
      Enum.map(req, fn {k, v} -> "#{k}: #{py_type(v)}" end) ++
        Enum.map(opt, fn {k, v} -> "#{k}: #{py_type(v)} = None" end)

    params = if args == [], do: "", else: "*, " <> Enum.join(args, ", ")

    doc = description |> to_string() |> String.trim() |> String.replace(~s("""), ~s('''))
    doc = if doc == "", do: "", else: "\n    \"\"\"#{indent(doc)}\"\"\""

    "def #{name}(#{params}) -> Any:#{doc}"
  end

  defp indent(text), do: String.replace(text, "\n", "\n    ")

  defp py_type(%{"type" => "string", "enum" => values}) when is_list(values),
    do: "Literal[" <> Enum.map_join(values, ", ", &inspect/1) <> "]"

  defp py_type(%{"type" => "string"}), do: "str"
  defp py_type(%{"type" => "integer"}), do: "int"
  defp py_type(%{"type" => "number"}), do: "float"
  defp py_type(%{"type" => "boolean"}), do: "bool"
  defp py_type(%{"type" => "array", "items" => items}) when is_map(items), do: "list[#{py_type(items)}]"
  defp py_type(%{"type" => "array"}), do: "list"
  defp py_type(%{"type" => "object"}), do: "dict"
  defp py_type(%{"type" => [type | _]} = schema), do: py_type(%{schema | "type" => type})
  defp py_type(_), do: "Any"

  @doc """
  The task input a code worker is sent: the model's program, the functions
  it may call (name, pack, description, schema), the journal of inner calls
  so far, and the limits.
  """
  @spec task_input(map(), [Tool.t()], [map()], map()) :: map()
  def task_input(arguments, functions, journal, limits \\ %{}) do
    %{
      "code" => (is_map(arguments) && arguments["code"]) || "",
      "functions" =>
        Enum.map(functions, fn t ->
          %{"name" => t.name, "pack" => Map.get(t, :pack), "description" => t.description, "parameters" => t.input_schema}
        end),
      "journal" => journal,
      "limits" => Map.merge(@default_limits, limits)
    }
  end

  @doc "The id of the inner call `seq` of the program `parent_id`."
  def inner_id(parent_id, seq), do: "#{parent_id}.#{seq}"
end
