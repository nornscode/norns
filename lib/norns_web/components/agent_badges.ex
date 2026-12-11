defmodule NornsWeb.AgentBadges do
  @moduledoc "The subagents a worker or gard serves, as small badges."
  use Phoenix.Component

  attr :agents, :any, required: true, doc: ":all or a list of realm ids"
  attr :names, :map, default: %{}, doc: "realm id => slug"

  def agent_badges(%{agents: :all} = assigns) do
    ~H"""
    <span class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5" title="serves every realm">all realms</span>
    """
  end

  def agent_badges(assigns) do
    ~H"""
    <%= for id <- @agents || [] do %>
      <span class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5" title="agent"><%= @names[id] || "agent #{id}" %></span>
    <% end %>
    """
  end
end
