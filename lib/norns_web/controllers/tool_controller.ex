defmodule NornsWeb.ToolController do
  use NornsWeb, :controller

  alias Norns.Tools.Catalog

  @doc """
  Tools an agent in this tenant can currently call.

  Answers the question you have to settle before writing an agent definition:
  will the tools I name actually be there? Worker tools exist only while their
  worker is connected, so `meta` reports how many are connected and whether an
  LLM worker is available — an empty list means something different in each
  case.
  """
  def index(conn, _params) do
    tenant = conn.assigns.current_tenant

    json(conn, %{
      data: tenant.id |> Catalog.for_tenant() |> Enum.map(&NornsWeb.JSON.tool/1),
      meta: Catalog.availability(tenant.id)
    })
  end

  @doc """
  Per-tool health over a window: calls, failures, latency, result size, and
  the estimated tokens results add to context. Narrowed to the key's realms.

  Params: `days` (default 7, at most 90), `agent_id`.
  """
  def health(conn, params) do
    days = params |> Map.get("days", "7") |> parse_days()

    rows =
      Norns.Tools.Health.summary(conn.assigns.current_tenant.id,
        realms: NornsWeb.RealmScope.realms(conn),
        since: DateTime.add(DateTime.utc_now(), -days, :day),
        agent_id: parse_id(params["agent_id"])
      )

    json(conn, %{data: rows, meta: %{days: days}})
  end

  defp parse_days(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n >= 1 -> min(n, 90)
      _ -> 7
    end
  end

  defp parse_id(nil), do: nil

  defp parse_id(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} -> n
      _ -> -1
    end
  end
end
