defmodule NornsWeb.PersonCaller do
  @moduledoc """
  The `caller` an app's key may send with a message: the person, signed in
  to the app, that the run is for. Only a key with `acts_for_people`
  (`Norns.Accounts.ApiKey`) may send one; the app vouches for the person,
  and the run's caller (`Norns.Runs.Caller`) becomes
  `%{"kind" => "person", "id" => "<key name>:<id>", "via" => "api"}`.

      "caller": {"id": "user_123", "name": "Dana"}
  """

  @doc "The error shown for a malformed caller."
  def error, do: "must be an object with id (1-128 characters) and an optional name (up to 100)"

  @doc """
  Put the person on `origin`. `nil` leaves it as it is. A caller from a key
  that may not name one is `{:error, :caller_not_allowed}`.
  """
  def put(origin, nil, _allowed?), do: {:ok, origin}
  def put(_origin, _caller, false), do: {:error, :caller_not_allowed}

  def put(origin, %{"id" => id} = caller, true) when is_binary(id) do
    id = String.trim(id)
    name = caller["name"]

    cond do
      id == "" or String.length(id) > 128 -> {:error, :bad_caller}
      not (is_nil(name) or (is_binary(name) and String.length(name) <= 100)) -> {:error, :bad_caller}
      true -> {:ok, Map.put(origin, "person", compact(%{"id" => id, "name" => blank_nil(name)}))}
    end
  end

  def put(_origin, _caller, true), do: {:error, :bad_caller}

  defp blank_nil(nil), do: nil
  defp blank_nil(name), do: if(String.trim(name) == "", do: nil, else: String.trim(name))

  defp compact(map), do: Map.reject(map, fn {_k, v} -> is_nil(v) end)
end
