defmodule NornsWeb.RealmBadges do
  @moduledoc "The realms a worker or gard serves, as small badges."
  use Phoenix.Component

  attr :realms, :any, required: true, doc: ":all or a list of realm ids"
  attr :names, :map, default: %{}, doc: "realm id => slug"

  def realm_badges(%{realms: :all} = assigns) do
    ~H"""
    <span class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5" title="serves every realm">all realms</span>
    """
  end

  def realm_badges(assigns) do
    ~H"""
    <%= for id <- @realms || [] do %>
      <span class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5" title="realm"><%= @names[id] || "realm #{id}" %></span>
    <% end %>
    """
  end
end
