defmodule NornsWeb.AgentBadges do
  @moduledoc "The subagents a worker or gard serves, as small badges."
  use Phoenix.Component

  attr :agents, :any, required: true, doc: ":all or a list of agent ids"
  attr :names, :map, default: %{}, doc: "agent id => slug"

  def agent_badges(%{agents: :all} = assigns) do
    ~H"""
    <span class="font-mono text-[11px] text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5" title="serves every agent">all agents</span>
    """
  end

  def agent_badges(assigns) do
    ~H"""
    <%= for id <- @agents || [] do %>
      <span class="font-mono text-[11px] text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5" title="agent"><%= @names[id] || "agent #{id}" %></span>
    <% end %>
    """
  end
end
