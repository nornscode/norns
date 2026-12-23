defmodule NornsWeb.OpenApiTest do
  # openapi.yaml is what the docs site's API reference is built from
  # (site/), so a route missing here is a route missing from the docs.
  use ExUnit.Case, async: true

  @spec_path Path.expand("../../openapi.yaml", __DIR__)
  @methods ~w(get post put patch delete)

  # Routes left out of the spec, with the reason.
  @undocumented %{
    "POST /hooks/{}" => "public webhook ingress, called by third-party services; see the webhooks guide"
  }

  setup_all do
    {:ok, _} = Application.ensure_all_started(:yamerl)
    %{spec: YamlElixir.read_from_file!(@spec_path)}
  end

  test "every /api/v2 route is in openapi.yaml, and nothing else is", %{spec: spec} do
    routes = MapSet.new(routes())
    documented = MapSet.new(documented(spec))
    left_out = @undocumented |> Map.keys() |> MapSet.new()

    missing = routes |> MapSet.difference(documented) |> MapSet.difference(left_out) |> Enum.sort()
    stale = documented |> MapSet.difference(routes) |> Enum.sort()

    assert missing == [], "add these routes to openapi.yaml: #{Enum.join(missing, ", ")}"
    assert stale == [], "openapi.yaml has operations the router doesn't: #{Enum.join(stale, ", ")}"
  end

  test "every operation has a summary, a tag and its own operationId", %{spec: spec} do
    operations = for {_path, item} <- spec["paths"], {method, op} <- item, method in @methods, do: op

    for op <- operations do
      assert op["summary"] not in [nil, ""], "no summary: #{inspect(op["operationId"])}"
      assert [_ | _] = op["tags"], "no tag: #{op["operationId"]}"
    end

    ids = Enum.map(operations, & &1["operationId"])
    assert nil not in ids
    assert ids -- Enum.uniq(ids) == []
  end

  # `resources` serves an update as both PATCH and PUT, from one action.
  # PATCH is the documented one.
  defp routes do
    all =
      for %{path: "/api/v2" <> path, verb: verb, plug: plug, plug_opts: action} <- Phoenix.Router.routes(NornsWeb.Router),
          do: {verb, String.replace(path, ~r/:\w+/, "{}"), {plug, action}}

    for {verb, path, action} <- all, verb != :put or {:patch, path, action} not in all do
      "#{verb |> to_string() |> String.upcase()} #{path}"
    end
  end

  defp documented(spec) do
    for {path, item} <- spec["paths"], {method, _op} <- item, method in @methods do
      "#{String.upcase(method)} #{String.replace(path, ~r/\{\w+\}/, "{}")}"
    end
  end
end
