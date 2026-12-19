defmodule NornsWeb.UI do
  @moduledoc """
  Small pieces every dashboard page shares, so pages look alike.
  """
  use Phoenix.Component

  @doc """
  Breadcrumbs above a page title: the pages above this one, as a path.

      <.crumbs>
        <:crumb navigate="/tools">tools</:crumb>
        <:crumb navigate="/tools/packs/reports">reports</:crumb>
        <:crumb>daily_report_data</:crumb>
      </.crumbs>

  A crumb with `navigate` or `patch` is a link; the last one, without
  either, is the current page.
  """
  attr :id, :string, default: nil
  attr :class, :string, default: "mb-4"

  slot :crumb, required: true do
    attr :navigate, :string
    attr :patch, :string
    attr :id, :string
  end

  def crumbs(assigns) do
    ~H"""
    <nav id={@id} aria-label="breadcrumb" class={["crumbs flex flex-wrap items-center gap-x-1.5 gap-y-1", @class]}>
      <%= for {crumb, i} <- Enum.with_index(@crumb) do %>
        <span :if={i > 0} class="sep" aria-hidden="true">/</span>
        <%= cond do %>
          <% crumb[:navigate] -> %>
            <.link id={crumb[:id]} navigate={crumb.navigate}><%= render_slot(crumb) %></.link>
          <% crumb[:patch] -> %>
            <.link id={crumb[:id]} patch={crumb.patch}><%= render_slot(crumb) %></.link>
          <% true -> %>
            <span id={crumb[:id]} aria-current="page"><%= render_slot(crumb) %></span>
        <% end %>
      <% end %>
    </nav>
    """
  end
end
