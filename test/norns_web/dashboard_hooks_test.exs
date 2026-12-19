defmodule NornsWeb.DashboardHooksTest do
  use ExUnit.Case, async: false

  alias NornsWeb.DashboardHooks

  defmodule Assign do
    def on_mount(:default, _params, session, socket),
      do: {:cont, Phoenix.Component.assign(socket, :account_menu, [{"Other", "/accounts/#{session["n"]}/switch"}])}
  end

  defmodule Stop do
    def on_mount(:gone, _params, _session, socket), do: {:halt, Phoenix.Component.assign(socket, :stopped, true)}
  end

  setup do
    previous = Application.get_env(:norns, :dashboard_on_mount)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:norns, :dashboard_on_mount, previous),
        else: Application.delete_env(:norns, :dashboard_on_mount)
    end)

    %{socket: %Phoenix.LiveView.Socket{}}
  end

  test "no hooks: continues unchanged", %{socket: socket} do
    Application.delete_env(:norns, :dashboard_on_mount)
    assert {:cont, ^socket} = DashboardHooks.on_mount(:default, %{}, %{}, socket)
  end

  test "runs the app's hooks in order and stops at a halt", %{socket: socket} do
    Application.put_env(:norns, :dashboard_on_mount, [Assign])
    assert {:cont, socket2} = DashboardHooks.on_mount(:default, %{}, %{"n" => 7}, socket)
    assert socket2.assigns.account_menu == [{"Other", "/accounts/7/switch"}]

    Application.put_env(:norns, :dashboard_on_mount, [{Stop, :gone}, Assign])
    assert {:halt, socket3} = DashboardHooks.on_mount(:default, %{}, %{"n" => 7}, socket)
    assert socket3.assigns.stopped
    refute Map.has_key?(socket3.assigns, :account_menu)
  end
end
