defmodule NornsWeb.DashboardSession do
  @moduledoc """
  Who a dashboard session is signed in as, and whether it still counts.

  Signing in with an API key ties the session to that key: once the key is
  revoked or replaced, the session ends, open pages included. An embedding
  app with its own sign-in vouches for its sessions with `config :norns,
  :dashboard_session_check, {module, function}`, called with the session and
  true when it still holds. A session neither accounts for is not signed in.

  `on_mount` makes the check for LiveViews, which can mount and stay open
  without a new request. `NornsWeb.DashboardHooks` runs it on core's pages;
  an app's own live sessions add it themselves.
  """

  alias Norns.Accounts
  alias Norns.Accounts.ApiKey

  @doc "Sign the browser in with a key that has the account's full power."
  def sign_in(conn, %ApiKey{} = key) do
    conn
    |> Plug.Conn.configure_session(renew: true)
    |> Plug.Conn.clear_session()
    |> Plug.Conn.put_session(:account_id, key.account_id)
    |> Plug.Conn.put_session(:api_key, %{"id" => key.id, "print" => print(key)})
  end

  @doc "Whether `session` (string keys, as `get_session/1` gives) is still signed in."
  def live?(%{"account_id" => account_id} = session) when not is_nil(account_id),
    do: key(session) != nil or app_session?(session)

  def live?(_session), do: false

  # The key behind the session, while it is still issued with the same token.
  defp key(%{"account_id" => account_id, "api_key" => %{"id" => id, "print" => print}}) do
    with %ApiKey{account_id: ^account_id} = key <- Norns.Repo.get(ApiKey, id),
         true <- ApiKey.full?(key) and print(key) == print do
      key
    else
      _ -> nil
    end
  end

  defp key(_session), do: nil

  # Changes when the key's token does. The cookie is signed, not secret, so
  # it holds a hash of the stored hash.
  defp print(%ApiKey{token_hash: hash}), do: :crypto.hash(:sha256, hash) |> Base.url_encode64(padding: false)

  defp app_session?(session) do
    case Application.get_env(:norns, :dashboard_session_check) do
      {module, function} -> apply(module, function, [session]) == true
      nil -> false
    end
  end

  def on_mount(:default, _params, session, socket) do
    cond do
      # Pages show their own signed-out notice.
      is_nil(session["account_id"]) ->
        {:cont, socket}

      not live?(session) ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/")}

      key = key(session) ->
        {:cont, watch(socket, key, session)}

      true ->
        {:cont, socket}
    end
  end

  defp watch(socket, key, session) do
    if Phoenix.LiveView.connected?(socket),
      do: Phoenix.PubSub.subscribe(Norns.PubSub, Accounts.api_key_topic(key))

    Phoenix.LiveView.attach_hook(socket, :dashboard_session, :handle_info, fn
      {:api_key_revoked, _id}, socket ->
        if live?(session), do: {:halt, socket}, else: {:halt, Phoenix.LiveView.redirect(socket, to: "/")}

      _message, socket ->
        {:cont, socket}
    end)
  end
end
