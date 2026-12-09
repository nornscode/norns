defmodule NornsWeb.Layouts do
  use NornsWeb, :html
  import Plug.CSRFProtection, only: [get_csrf_token: 0]

  embed_templates "layouts/*"

  @core_nav [
    {"activity", [{"agents", "/"}, {"runs", "/runs"}, {"costs", "/costs"}]},
    {"infrastructure", [{"workers", "/workers"}, {"gards", "/gards"}, {"tools", "/tools"}]}
  ]

  @doc """
  The sidebar's sections for a tenant: core's, then the embedding app's
  (`extra_nav/1`). An app section whose heading matches one of core's adds
  its links to the end of that section instead of starting another.
  """
  def nav_sections(tenant) do
    Enum.reduce(extra_nav(tenant), @core_nav, fn {heading, links}, sections ->
      if List.keymember?(sections, heading, 0) do
        Enum.map(sections, fn
          {^heading, existing} -> {heading, existing ++ links}
          section -> section
        end)
      else
        sections ++ [{heading, links}]
      end
    end)
  end

  @doc """
  Sidebar sections an embedding app adds after core's, from
  `config :norns, :extra_nav`:

    * a list of `{label, path}` links, shown under "more";
    * `{module, function}`, called with the signed-in tenant (or `nil`) and
      returning `[{heading, [{label, path}]}]`, so an app can show a section
      to some tenants only (an operator section, say). A heading core
      already uses ("activity", "infrastructure") adds to that section.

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
