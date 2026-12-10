defmodule NornsWeb.AgentGraph do
  @moduledoc """
  Draws a `Norns.Agents.Graph`: agents as boxes, left to right from entry
  points, with an arrow for each launch edge. Solid arrows have happened (the
  label counts launches); dashed ones are allowed by an allowlist but have
  never been used. Plain HTML boxes over an SVG of the edges, so the boxes
  are ordinary LiveView links.
  """
  use Phoenix.Component

  alias Norns.Agents.Graph

  @node_w 184
  @node_h 52
  @gap_x 80
  @gap_y 18
  @pad 12
  # Room under the boxes for edges that loop back to an earlier column.
  @loop_room 36

  attr :graph, Graph, required: true
  attr :focus, :integer, default: nil, doc: "agent id to highlight"
  attr :id, :string, default: "agent-graph"

  def agent_graph(assigns) do
    layout = Graph.layout(assigns.graph)
    positions = layout.positions
    back_edges? = Enum.any?(assigns.graph.edges, fn e -> elem(positions[e.to], 0) <= elem(positions[e.from], 0) end)

    width = @pad * 2 + layout.columns * @node_w + max(layout.columns - 1, 0) * @gap_x
    height = @pad * 2 + layout.rows * @node_h + max(layout.rows - 1, 0) * @gap_y + if(back_edges?, do: @loop_room, else: 0)

    nodes =
      Enum.map(assigns.graph.nodes, fn node ->
        {x, y} = origin(positions[node.agent.id])
        Map.merge(node, %{x: x, y: y})
      end)

    edges = Enum.map(assigns.graph.edges, &Map.merge(&1, path(&1, positions)))

    assigns = assign(assigns, width: width, height: height, nodes: nodes, edges: edges, node_w: @node_w, node_h: @node_h)

    ~H"""
    <div id={@id} class="overflow-x-auto">
      <div class="relative" style={"width: #{@width}px; height: #{@height}px"}>
        <svg class="absolute inset-0 text-gray-400 dark:text-gray-600" width={@width} height={@height} aria-hidden="true">
          <defs>
            <marker id={"#{@id}-arrow"} viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
              <path d="M 0 0 L 10 5 L 0 10 z" fill="currentColor" />
            </marker>
          </defs>
          <%= for edge <- @edges do %>
            <path d={edge.d} fill="none" stroke="currentColor" stroke-width="1.5"
              stroke-dasharray={if edge.launches == 0, do: "5 4"}
              marker-end={"url(##{@id}-arrow)"} />
            <%= if edge.launches > 0 do %>
              <text x={edge.label_x} y={edge.label_y} text-anchor="middle" class="fill-gray-500 dark:fill-gray-500" font-size="10">
                &times;<%= edge.launches %>
              </text>
            <% end %>
          <% end %>
        </svg>
        <%= for node <- @nodes do %>
          <.link navigate={"/agents/#{node.agent.id}"}
            data-agent={node.agent.name}
            style={"left: #{node.x}px; top: #{node.y}px; width: #{@node_w}px; height: #{@node_h}px"}
            class={[
              "absolute flex flex-col justify-center rounded border px-3 bg-white dark:bg-gray-950 hover:border-blue-400 dark:hover:border-blue-500",
              node.role == "entry_point" && "border-blue-300 dark:border-blue-800",
              node.role != "entry_point" && "border-gray-300 dark:border-gray-700",
              node.agent.id == @focus && "ring-2 ring-blue-400/60"
            ]}>
            <span class="text-sm text-gray-900 dark:text-white truncate"><%= node.agent.name %></span>
            <span class={["text-[11px] truncate", role_color(node.role)]}>
              <%= role_label(node.role) %><%= if node.role_source == :declared, do: " · pinned" %>
            </span>
          </.link>
        <% end %>
      </div>
    </div>
    """
  end

  @doc "A small badge for an agent's role."
  attr :role, :string, required: true
  attr :class, :any, default: nil

  def role_badge(assigns) do
    ~H"""
    <span class={["text-xs border rounded px-1.5", badge_color(@role), @class]}><%= role_label(@role) %></span>
    """
  end

  def role_label("entry_point"), do: "entry point"
  def role_label("subagent"), do: "sub-agent"
  def role_label(_), do: "agent"

  defp role_color("entry_point"), do: "text-blue-600 dark:text-blue-400"
  defp role_color(_), do: "text-gray-500"

  defp badge_color("entry_point"), do: "text-blue-700 dark:text-blue-400 border-blue-200 dark:border-blue-900"
  defp badge_color(_), do: "text-gray-600 dark:text-gray-400 border-gray-300 dark:border-gray-700"

  defp origin({col, row}), do: {@pad + col * (@node_w + @gap_x), @pad + row * (@node_h + @gap_y)}

  defp path(edge, positions) do
    {fc, _} = from_pos = positions[edge.from]
    {tc, _} = to_pos = positions[edge.to]
    {fx, fy} = origin(from_pos)
    {tx, ty} = origin(to_pos)

    if tc > fc do
      # Forward: right side of the launcher to the left side of the child.
      # The curve ends level, so the count sits by the arrow on the side the
      # curve doesn't come from.
      x1 = fx + @node_w
      y1 = fy + div(@node_h, 2)
      x2 = tx - 2
      y2 = ty + div(@node_h, 2)
      dx = div(x2 - x1, 2)

      %{d: "M #{x1} #{y1} C #{x1 + dx} #{y1}, #{x2 - dx} #{y2}, #{x2} #{y2}", label_x: x2 - 20, label_y: if(y2 > y1, do: y2 + 14, else: y2 - 6)}
    else
      # Back to an earlier (or the same) column: loop under the boxes.
      x1 = fx + div(@node_w, 2) + 12
      y1 = fy + @node_h
      x2 = tx + div(@node_w, 2) - 12
      y2 = ty + @node_h + 2
      low = max(y1, y2) + @loop_room - 6

      %{d: "M #{x1} #{y1} C #{x1} #{low}, #{x2} #{low}, #{x2} #{y2}", label_x: div(x1 + x2, 2), label_y: low - 2}
    end
  end
end
