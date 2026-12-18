defmodule Norns.Tools.CodeTest do
  use ExUnit.Case, async: true

  alias Norns.Subagents.ToolPolicy
  alias Norns.Tools.{Code, Tool}

  defp tool(name, schema, opts \\ []),
    do: %Tool{name: name, description: Keyword.get(opts, :description, "Does #{name}."), input_schema: schema, pack: opts[:pack], source: {:remote, :w}}

  test "the policy turns it on with load code or code true" do
    assert Code.enabled?(ToolPolicy.from_config(%{"tools" => %{"load" => "code"}}))
    assert Code.enabled?(ToolPolicy.from_config(%{"tools" => %{"code" => true}}))
    refute Code.enabled?(ToolPolicy.from_config(%{"tools" => %{"code" => "yes"}}))
    refute Code.enabled?(ToolPolicy.from_config(%{}))
  end

  test "stubs are keyword-only, required first, typed from the schema" do
    stub =
      Code.stub(
        tool("search", %{
          "type" => "object",
          "properties" => %{
            "query" => %{"type" => "string"},
            "labels" => %{"type" => "array", "items" => %{"type" => "string"}},
            "order" => %{"type" => "string", "enum" => ["new", "old"]},
            "limit" => %{"type" => "integer"},
            "filters" => %{"type" => "object"},
            "x" => %{}
          },
          "required" => ["query"]
        })
      )

    assert stub =~
             ~s{def search(*, query: str, filters: dict = None, labels: list[str] = None, limit: int = None, order: Literal["new", "old"] = None, x: Any = None) -> Any:}

    assert stub =~ ~s{"""Does search."""}
    assert Code.stub(tool("now", %{})) =~ "def now() -> Any:"
  end

  test "a description's triple quotes cannot end the docstring" do
    assert Code.stub(tool("t", %{}, description: ~s{say """hi"""})) =~ ~s{say '''hi'''}
  end

  test "load code offers built-ins, always_loaded and run_code" do
    policy = ToolPolicy.from_config(%{"tools" => %{"load" => "code", "always_loaded" => ["web"]}})
    builtin = %Tool{name: "wait", description: "Wait.", input_schema: %{}, source: :builtin}
    tools = [builtin, tool("a", %{}, pack: "web"), tool("b", %{}), tool("run_code", %{}, description: "worker's own")]

    {offered, []} = Code.shape(tools, policy, &{&1, []})
    assert Enum.map(offered, & &1.name) == ["wait", "a", "run_code"]
    run_code = List.last(offered)
    assert run_code.description =~ "def a() -> Any:"
    assert run_code.description =~ "def b() -> Any:"
    refute run_code.description =~ "def wait"
    refute run_code.description =~ "worker's own"
  end

  test "without code mode a worker's run_code is never offered" do
    {offered, []} = Code.shape([tool("run_code", %{}), tool("b", %{})], %ToolPolicy{}, &{&1, []})
    assert Enum.map(offered, & &1.name) == ["b"]
  end

  test "a large set is listed by name, with describe()" do
    long = String.duplicate("x", 400)
    tools = for i <- 1..60, do: tool("t#{i}", %{}, pack: "p", description: long)
    description = Code.description(tools)
    assert description =~ "describe("
    assert description =~ "p: t1, t2"
    refute description =~ "def t1"
  end

  test "the task input carries the program, functions, journal and limits" do
    input = Code.task_input(%{"code" => "1"}, [tool("a", %{"type" => "object"}, pack: "web")], [%{"seq" => 1}])
    assert input["code"] == "1"
    assert [%{"name" => "a", "pack" => "web", "parameters" => %{"type" => "object"}}] = input["functions"]
    assert input["journal"] == [%{"seq" => 1}]
    assert input["limits"]["max_calls"] == 20
  end
end
