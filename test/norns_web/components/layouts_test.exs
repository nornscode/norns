defmodule NornsWeb.LayoutsTest do
  use ExUnit.Case, async: false

  alias NornsWeb.Layouts

  defmodule Nav do
    def sections(%{name: "ops"}), do: [{"operator", [{"telemetry", "/telemetry"}]}, {"empty", []}]
    def sections(_tenant), do: [{"operator", []}]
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
end
