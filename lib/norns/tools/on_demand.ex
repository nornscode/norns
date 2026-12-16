defmodule Norns.Tools.OnDemand do
  @moduledoc """
  Tools loaded on demand: a subagent with many tools is sent their names
  only, and loads the definitions it needs with the `find_tools` built-in.

  Every tool definition goes to the model on every step, and with a hundred
  tools that is most of the prompt. With `"load": "on_demand"` in a
  subagent's tool policy (`Norns.Subagents.ToolPolicy`) the model is
  offered in full only:

    * the built-ins,
    * the tools named in `always_loaded` (by tool name or pack),
    * the tools it loaded with `find_tools`, or called, in the history it
      is sent, so a load lasts while it stays in the context window,

  and `find_tools`, whose description lists every other allowed tool by
  name, grouped by pack. The model calls `find_tools` with names, packs or
  a search, and the definitions are in its tool list on the next step.

  What is loaded is read from the history each step, not kept in the
  process, so a resumed or replayed run offers what the original offered.

  This only changes what the model is shown. A call is authorized by the
  tool policy as before, so a model that calls an allowed tool it never
  loaded is served.
  """

  alias Norns.Subagents.ToolPolicy
  alias Norns.Tools.{Builtins, Tool}

  @name "find_tools"
  @max_matches 8

  @doc "The name of the built-in that loads tools."
  def name, do: @name

  @doc "Whether the policy loads tools on demand."
  @spec enabled?(ToolPolicy.t()) :: boolean()
  def enabled?(%ToolPolicy{load: :on_demand}), do: true
  def enabled?(_), do: false

  @doc """
  Split the tools a subagent is allowed into those offered in full this
  step and those listed by name only. `messages` is the history being sent.

  Returns `{offered, deferred}`, both in the order given. `offered` ends
  with `find_tools` when anything is deferred.
  """
  @spec split([Tool.t()], ToolPolicy.t(), [map()]) :: {[Tool.t()], [Tool.t()]}
  def split(tools, %ToolPolicy{} = policy, messages) do
    loaded = loaded_names(messages)

    {offered, deferred} =
      Enum.split_with(tools, fn tool ->
        Builtins.builtin?(tool.name) or tool.name in loaded or always?(policy, tool)
      end)

    case deferred do
      [] -> {offered, []}
      _ -> {offered ++ [tool(deferred)], deferred}
    end
  end

  defp always?(%ToolPolicy{always_loaded: always}, tool),
    do: tool.name in always or (Map.get(tool, :pack) != nil and Map.get(tool, :pack) in always)

  @doc """
  Names loaded in this history: what `find_tools` results loaded, and every
  tool the model called.
  """
  @spec loaded_names([map()]) :: MapSet.t()
  def loaded_names(messages) do
    Enum.reduce(messages, MapSet.new(), fn msg, acc ->
      acc
      |> MapSet.union(MapSet.new(found(msg)))
      |> MapSet.union(MapSet.new(called(msg)))
    end)
  end

  defp found(msg) do
    if field(msg, :kind) == @name do
      case field(msg, :data) do
        %{} = data -> List.wrap(data["loaded"] || data[:loaded])
        _ -> []
      end
    else
      []
    end
  end

  defp called(msg) do
    msg
    |> field(:tool_calls)
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"name" => name} -> [name]
      %{name: name} -> [name]
      _ -> []
    end)
  end

  defp field(msg, key) when is_map(msg),
    do: Map.get(msg, key) || Map.get(msg, Atom.to_string(key))

  defp field(_msg, _key), do: nil

  @doc "The `find_tools` built-in, listing the deferred tools by pack."
  @spec tool([Tool.t()]) :: Tool.t()
  def tool(deferred) do
    %Tool{
      name: @name,
      description: description(deferred),
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "names" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Tools to load, by name"
          },
          "packs" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Load every tool in these packs"
          },
          "query" => %{
            "type" => "string",
            "description" =>
              "Words describing what you need; loads the #{@max_matches} best matches by name and description"
          }
        }
      },
      source: :builtin
    }
  end

  defp description(deferred) do
    index =
      deferred
      |> Enum.group_by(&(Map.get(&1, :pack) || "other"))
      |> Enum.sort_by(fn {pack, _} -> {pack == "other", pack} end)
      |> Enum.map_join("\n", fn {pack, tools} ->
        "#{pack}: " <> Enum.map_join(tools, ", ", & &1.name)
      end)

    """
    Load more tools. The tools below are available to you, but only their names are shown; \
    you cannot call one until it is loaded. Load what a task needs by name, by pack or with a \
    search, ideally everything in one call. Loaded tools are in your tool list from the next \
    step and stay there for the rest of the conversation.

    Not loaded, by pack:
    #{index}\
    """
  end

  @doc """
  Resolve a `find_tools` call against the tools the subagent is allowed
  (`allowed`, built-ins excluded). Returns the data its result carries:
  `loaded` (names), `tools` (name and short description of each) and
  `unknown` (names asked for that it is not allowed or that no worker
  serves).
  """
  @spec find([Tool.t()], map()) :: {:ok, map()} | {:error, String.t()}
  def find(allowed, args) when is_map(args) do
    allowed = Enum.reject(allowed, &(Builtins.builtin?(&1.name) or &1.name == @name))
    names = strings(args["names"])
    packs = strings(args["packs"])
    query = if is_binary(args["query"]), do: String.trim(args["query"]), else: ""

    if names == [] and packs == [] and query == "" do
      {:error, "Give names, packs or a query."}
    else
      by_name = Enum.filter(allowed, &(&1.name in names))
      by_pack = Enum.filter(allowed, &(Map.get(&1, :pack) in packs))
      by_query = search(allowed, query)

      found = Enum.uniq_by(by_name ++ by_pack ++ by_query, & &1.name)
      known = MapSet.new(allowed, & &1.name)
      unknown = Enum.reject(names, &MapSet.member?(known, &1))

      {:ok,
       %{
         "loaded" => Enum.map(found, & &1.name),
         "tools" =>
           Enum.map(found, &%{"name" => &1.name, "description" => summary(&1.description)}),
         "unknown" => unknown
       }}
    end
  end

  def find(allowed, _args), do: find(allowed, %{})

  @doc "The text of a `find_tools` result, for workers that render content."
  @spec content(map()) :: String.t()
  def content(%{"tools" => []} = data) do
    "No tools matched." <> unknown_line(data)
  end

  def content(%{"tools" => tools} = data) do
    "Loaded; in your tool list from the next step:\n" <>
      Enum.map_join(tools, "\n", &"- #{&1["name"]}: #{&1["description"]}") <> unknown_line(data)
  end

  defp unknown_line(%{"unknown" => [_ | _] = unknown}),
    do: "\nNot available: " <> Enum.join(unknown, ", ")

  defp unknown_line(_), do: ""

  # Words in the query against each tool's name (weighted) and description.
  defp search(_allowed, ""), do: []

  defp search(allowed, query) do
    words =
      query
      |> String.downcase()
      |> String.split(~r/[^a-z0-9]+/, trim: true)
      |> Enum.reject(&(String.length(&1) < 3))

    allowed
    |> Enum.map(fn tool -> {score(tool, words), tool} end)
    |> Enum.filter(fn {score, _} -> score > 0 end)
    |> Enum.sort_by(fn {score, _} -> -score end)
    |> Enum.take(@max_matches)
    |> Enum.map(fn {_, tool} -> tool end)
  end

  defp score(tool, words) do
    name = String.downcase(tool.name)
    pack = String.downcase(Map.get(tool, :pack) || "")
    desc = String.downcase(tool.description || "")

    Enum.reduce(words, 0, fn word, acc ->
      acc +
        if(String.contains?(name, word), do: 3, else: 0) +
        if(pack == word, do: 2, else: 0) +
        if(String.contains?(desc, word), do: 1, else: 0)
    end)
  end

  # The first sentence, capped: enough to tell tools apart in the result.
  defp summary(nil), do: ""

  defp summary(description) do
    sentence = description |> String.split(~r/(?<=[.!?])\s/, parts: 2) |> hd()
    if String.length(sentence) > 160, do: String.slice(sentence, 0, 157) <> "...", else: sentence
  end

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(name) when is_binary(name), do: [name]
  defp strings(_), do: []
end
