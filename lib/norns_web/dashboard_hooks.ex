defmodule NornsWeb.DashboardHooks do
  @moduledoc """
  `on_mount` for every dashboard LiveView: checks the session is still signed
  in (`NornsWeb.DashboardSession`), then runs an embedding app's hooks, so
  the app can add to it without forking core's router. `config :norns,
  :dashboard_on_mount` names the hooks, as a list of modules or `{module, arg}`; each is called
  like any `on_mount` and may assign, redirect, or halt.

  Norns Cloud uses it to check the person signed in is still a member of the
  account and to fill `:account_menu`, the other accounts the layout offers
  to switch to (`NornsWeb.Layouts.account_menu/1`).
  """

  def on_mount(:default, params, session, socket) do
    [NornsWeb.DashboardSession | hooks()]
    |> Enum.reduce_while({:cont, socket}, fn hook, {:cont, socket} ->
      {module, arg} = normalize(hook)

      case module.on_mount(arg, params, session, socket) do
        {:cont, socket} -> {:cont, {:cont, socket}}
        {:halt, socket} -> {:halt, {:halt, socket}}
      end
    end)
  end

  defp hooks, do: Application.get_env(:norns, :dashboard_on_mount, []) |> List.wrap()

  defp normalize({module, arg}), do: {module, arg}
  defp normalize(module) when is_atom(module), do: {module, :default}
end
