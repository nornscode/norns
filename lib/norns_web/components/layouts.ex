defmodule NornsWeb.Layouts do
  use NornsWeb, :html
  import Plug.CSRFProtection, only: [get_csrf_token: 0]

  embed_templates "layouts/*"

  # The first section has no heading: its links sit at the top level.
  @core_nav [
    {nil, [{"agents", "/"}, {"runs", "/runs"}, {"goals", "/goals"}, {"tools", "/tools"}]},
    {"infrastructure", [{"workers", "/workers"}, {"connections", "/connections"}, {"credentials", "/credentials"}]}
  ]

  # Collapsed by default and always last (see the app layout).
  @admin_nav {"account", [{"keys", "/keys"}, {"costs", "/costs"}]}

  @doc """
  The sidebar's sections for an account: core's, then the embedding app's
  (`extra_nav/1`), then "account". An app section whose heading matches one of
  core's adds its links to the end of that section instead of starting
  another. A `nil` heading is the untitled top-level section.
  """
  def nav_sections(account) do
    Enum.reduce(extra_nav(account), @core_nav ++ [@admin_nav], fn {heading, links}, sections ->
      if List.keymember?(sections, heading, 0) do
        Enum.map(sections, fn
          {^heading, existing} -> {heading, existing ++ links}
          section -> section
        end)
      else
        List.insert_at(sections, -2, {heading, links})
      end
    end)
  end

  @doc """
  Sidebar sections an embedding app adds after core's, from
  `config :norns, :extra_nav`:

    * a list of `{label, path}` links, shown under "more";
    * `{module, function}`, called with the signed-in account (or `nil`) and
      returning `[{heading, [{label, path}]}]`, so an app can show a section
      to some accounts only (an operator section, say). A heading core
      already uses (`nil` for the top level, "infrastructure", "account") adds
      to that section.

  Sections with no links are not shown.
  """
  def extra_nav(account) do
    sections =
      case Application.get_env(:norns, :extra_nav, []) do
        {module, function} -> apply(module, function, [account])
        links when is_list(links) -> [{"more", links}]
      end

    Enum.reject(sections, fn {_heading, links} -> links == [] end)
  end
  @doc """
  The light/dark switch: a moon while light (switch to dark), a sun while
  dark (switch to light). Same icons as nornscode.com.
  """
  attr :class, :string, default: ""

  def theme_toggle(assigns) do
    ~H"""
    <button type="button" onclick="toggleTheme()" aria-label="Toggle light and dark theme" title="Toggle theme" class={["inline-flex items-center", @class]}>
      <svg class="w-4 h-4 hidden dark:block" aria-hidden="true" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round">
        <circle cx="8" cy="8" r="3" />
        <path d="M8 1.5v1.8M8 12.7v1.8M14.5 8h-1.8M3.3 8H1.5M12.6 3.4l-1.3 1.3M4.7 11.3l-1.3 1.3M12.6 12.6l-1.3-1.3M4.7 4.7L3.4 3.4" />
      </svg>
      <svg class="w-4 h-4 dark:hidden" aria-hidden="true" viewBox="0 0 16 16" fill="currentColor">
        <path d="M6.8 1.8a6.4 6.4 0 108.6 8.6 5.3 5.3 0 01-8.6-8.6z" />
      </svg>
    </button>
    """
  end
end
