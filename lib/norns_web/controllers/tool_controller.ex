defmodule NornsWeb.ToolController do
  use NornsWeb, :controller

  alias Norns.Tools.Catalog

  @doc """
  Tools a subagent in this account can currently call.

  Answers the question you have to settle before writing a subagent definition:
  will the tools I name actually be there? Worker tools exist only while their
  worker is connected, so `meta` reports how many are connected and whether an
  LLM worker is available — an empty list means something different in each
  case.
  """
  def index(conn, _params) do
    account = conn.assigns.current_account

    json(conn, %{
      data: account.id |> Catalog.for_account() |> Enum.map(&NornsWeb.JSON.tool/1),
      meta: Catalog.availability(account.id)
    })
  end

  @doc """
  Per-tool health over a window: calls, failures, latency, result size, and
  the estimated tokens results add to context. Narrowed to the key's agents.

  Params: `days` (default 7, at most 90), `subagent_id`.
  """
  def health(conn, params) do
    days = params |> Map.get("days", "7") |> parse_days()

    rows =
      Norns.Tools.Health.summary(conn.assigns.current_account.id,
        agents: NornsWeb.AgentScope.agents(conn),
        since: DateTime.add(DateTime.utc_now(), -days, :day),
        subagent_id: parse_id(params["subagent_id"])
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
