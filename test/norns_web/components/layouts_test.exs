defmodule NornsWeb.LayoutsTest do
  use ExUnit.Case, async: false

  alias NornsWeb.Layouts

  defmodule Nav do
    def sections(%{name: "ops"}), do: [{"operator", [{"telemetry", "/telemetry"}]}, {"empty", []}]
    def sections(_account), do: [{"operator", []}]
  end

  defmodule InfraNav do
    def sections(_account), do: [{"infrastructure", [{"deployments", "/deployments"}]}, {"operator", [{"telemetry", "/telemetry"}]}]
  end

  setup do
    previous = Application.get_env(:norns, :extra_nav)

    on_exit(fn ->
      if previous, do: Application.put_env(:norns, :extra_nav, previous), else: Application.delete_env(:norns, :extra_nav)
    end)
  end

  test "no extra nav by default" do
    Application.delete_env(:norns, :extra_nav)
    assert Layouts.extra_nav(nil) == []
  end

  test "a list of links goes under more" do
    Application.put_env(:norns, :extra_nav, [{"deployments", "/deployments"}])
    assert Layouts.extra_nav(nil) == [{"more", [{"deployments", "/deployments"}]}]
  end

  test "a function decides per tenant, and empty sections are dropped" do
    Application.put_env(:norns, :extra_nav, {Nav, :sections})
    assert Layouts.extra_nav(%{name: "ops"}) == [{"operator", [{"telemetry", "/telemetry"}]}]
    assert Layouts.extra_nav(%{name: "someone"}) == []
    assert Layouts.extra_nav(nil) == []
  end

  test "nav_sections adds to a core section with the same heading, else appends" do
    Application.put_env(:norns, :extra_nav, [{"deployments", "/deployments"}])
    assert [{nil, _}, {"infrastructure", _}, {"more", [{"deployments", "/deployments"}]}, {"account", _}] = Layouts.nav_sections(nil)

    Application.put_env(:norns, :extra_nav, {InfraNav, :sections})

    assert Layouts.nav_sections(nil) == [
             {nil, [{"agents", "/"}, {"runs", "/runs"}, {"goals", "/goals"}, {"events", "/events"}, {"tools", "/tools"}]},
             {"infrastructure", [{"workers", "/workers"}, {"connections", "/connections"}, {"credentials", "/credentials"}, {"deployments", "/deployments"}]},
             {"operator", [{"telemetry", "/telemetry"}]},
             {"account", [{"keys", "/keys"}, {"costs", "/costs"}]}
           ]
  end
end
