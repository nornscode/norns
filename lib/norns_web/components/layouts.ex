defmodule NornsWeb.Layouts do
  use NornsWeb, :html
  import Plug.CSRFProtection, only: [get_csrf_token: 0]

  embed_templates "layouts/*"

  # The first section has no heading: its links sit at the top level.
  @core_nav [
    {nil, [{"agents", "/"}, {"runs", "/runs"}, {"goals", "/goals"}, {"events", "/events"}, {"tools", "/tools"}]},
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
  The signed-in account, at the foot of the sidebar. With `others` (the
  `:account_menu` assign an embedding app's `NornsWeb.DashboardHooks` hook
  fills, as `[{name, switch_path}]`) it opens a list of the person's other
  accounts; each is a POST to its switch path.
  """
  attr :account, :map, required: true
  attr :others, :list, default: []

  def account_menu(%{others: []} = assigns) do
    ~H"""
    <div class="truncate" title={"account: #{@account.name} (#{@account.slug})"}>
      <span class="font-mono text-[10.5px] uppercase tracking-[0.08em] text-gray-400 dark:text-gray-600">account</span>
      <span class="ml-1 text-gray-700 dark:text-gray-300"><%= @account.name %></span>
    </div>
    """
  end

  def account_menu(assigns) do
    ~H"""
    <details id="account-menu" class="group relative">
      <summary class="flex items-center gap-1 cursor-pointer list-none [&::-webkit-details-marker]:hidden hover:text-gray-700 dark:hover:text-gray-300" title={"account: #{@account.name} (#{@account.slug})"}>
        <span class="font-mono text-[10.5px] uppercase tracking-[0.08em] text-gray-400 dark:text-gray-600">account</span>
        <span class="ml-1 truncate text-gray-700 dark:text-gray-300"><%= @account.name %></span>
        <svg class="w-3 h-3 shrink-0 ml-auto transition-transform group-open:rotate-180" aria-hidden="true" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7.5L6 4.5l3 3" /></svg>
      </summary>
      <div class="absolute bottom-full left-0 right-0 mb-2 py-1 rounded border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 shadow-lg">
        <div class="px-3 pt-1 pb-1.5 font-mono text-[10.5px] uppercase tracking-[0.08em] text-gray-400 dark:text-gray-600">switch to</div>
        <form :for={{name, path} <- @others} method="post" action={path}>
          <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
          <button type="submit" class="block w-full text-left px-3 py-1.5 truncate text-gray-700 dark:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-800"><%= name %></button>
        </form>
      </div>
    </details>
    """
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
