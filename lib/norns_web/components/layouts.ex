defmodule NornsWeb.Layouts do
  use NornsWeb, :html
  import Plug.CSRFProtection, only: [get_csrf_token: 0]

  embed_templates "layouts/*"

  @doc """
  Sidebar sections an embedding app adds after core's, from
  `config :norns, :extra_nav`:

    * a list of `{label, path}` links, shown under "more";
    * `{module, function}`, called with the signed-in tenant (or `nil`) and
      returning `[{heading, [{label, path}]}]`, so an app can show a section
      to some tenants only (an operator section, say).

  Sections with no links are not shown.
  """
  def extra_nav(tenant) do
    sections =
      case Application.get_env(:norns, :extra_nav, []) do
        {module, function} -> apply(module, function, [tenant])
        links when is_list(links) -> [{"more", links}]
      end

    Enum.reject(sections, fn {_heading, links} -> links == [] end)
  end
end
