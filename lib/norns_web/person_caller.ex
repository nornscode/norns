defmodule NornsWeb.PersonCaller do
  @moduledoc """
  The `caller` an app's key may send with a message: the person, signed in
  to the app, that the run is for. Only a key with `acts_for_people`
  (`Norns.Accounts.ApiKey`) may send one; the app vouches for the person,
  and the run's caller (`Norns.Runs.Caller`) becomes
  `%{"kind" => "person", "id" => "<key name>:<id>", "via" => "api"}`.

      "caller": {"id": "user_123", "name": "Dana", "email": "dana@example.com"}

  `email` is the address the app verified for the person (their sign-in).
  It rides on the caller, so tools and the host can reach the person there.
  """

  @doc "The error shown for a malformed caller."
  def error,
    do: "must be an object with id (1-128 characters), an optional name (up to 100) and an optional verified email"

  @doc """
  Put the person on `origin`. `nil` leaves it as it is. A caller from a key
  that may not name one is `{:error, :caller_not_allowed}`.
  """
  def put(origin, nil, _allowed?), do: {:ok, origin}
  def put(_origin, _caller, false), do: {:error, :caller_not_allowed}

  def put(origin, %{"id" => id} = caller, true) when is_binary(id) do
    id = String.trim(id)
    name = caller["name"]
    email = caller["email"]

    cond do
      id == "" or String.length(id) > 128 -> {:error, :bad_caller}
      not (is_nil(name) or (is_binary(name) and String.length(name) <= 100)) -> {:error, :bad_caller}
      not (is_nil(email) or email?(email)) -> {:error, :bad_caller}
      true -> {:ok, Map.put(origin, "person", compact(%{"id" => id, "name" => blank_nil(name), "email" => normalize(email)}))}
    end
  end

  def put(_origin, _caller, true), do: {:error, :bad_caller}

  defp email?(email),
    do: is_binary(email) and String.length(email) <= 254 and Regex.match?(~r/\A[^\s@<>,]+@[^\s@<>,]+\.[^\s@<>,]+\z/, String.trim(email))

  defp normalize(nil), do: nil
  defp normalize(email), do: email |> String.trim() |> String.downcase()

  defp blank_nil(nil), do: nil
  defp blank_nil(name), do: if(String.trim(name) == "", do: nil, else: String.trim(name))

  defp compact(map), do: Map.reject(map, fn {_k, v} -> is_nil(v) end)
end
