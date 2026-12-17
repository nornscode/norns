defmodule Norns.OAuth.Presets do
  @moduledoc """
  Endpoints and default scopes for common services, so registering an app
  is a client id and secret. A provider's own fields override these.
  """

  @presets %{
    "google" => %{
      authorize_url: "https://accounts.google.com/o/oauth2/v2/auth",
      token_url: "https://oauth2.googleapis.com/token",
      userinfo_url: "https://openidconnect.googleapis.com/v1/userinfo",
      scopes: ["openid", "email"],
      # A refresh token on every consent, not only the first.
      auth_params: %{"access_type" => "offline", "prompt" => "consent"}
    },
    "microsoft" => %{
      authorize_url: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
      token_url: "https://login.microsoftonline.com/common/oauth2/v2.0/token",
      userinfo_url: "https://graph.microsoft.com/oidc/userinfo",
      scopes: ["openid", "email", "offline_access"]
    },
    # Dropbox's sign-in is OpenID Connect too; its userinfo is a POST
    # (`Norns.OAuth`). `offline` asks for a refresh token.
    "dropbox" => %{
      authorize_url: "https://www.dropbox.com/oauth2/authorize",
      token_url: "https://api.dropboxapi.com/oauth2/token",
      userinfo_url: "https://api.dropboxapi.com/2/openid/userinfo",
      scopes: ["openid", "email", "account_info.read"],
      auth_params: %{"token_access_type" => "offline"}
    },
    "github" => %{
      authorize_url: "https://github.com/login/oauth/authorize",
      token_url: "https://github.com/login/oauth/access_token",
      userinfo_url: "https://api.github.com/user",
      scopes: ["read:user"]
    }
  }

  @doc """
  Last touches on the consent-page query. Google picks the signed-in
  browser account on its own; `select_account` lets the person choose, so a
  second account can be added.
  """
  def auth_params(query, %{preset: "google"}) do
    prompts = String.split(query["prompt"] || "", " ", trim: true)
    if "select_account" in prompts, do: query, else: Map.put(query, "prompt", Enum.join(prompts ++ ["select_account"], " "))
  end

  def auth_params(query, _provider), do: query

  def names, do: @presets |> Map.keys() |> Enum.sort()
  def get(nil), do: nil
  def get(name), do: Map.get(@presets, name)

  @doc "A display name for a provider: the preset's, capitalized, else its own name."
  def label(%{preset: "github"}), do: "GitHub"
  def label(%{preset: preset}) when is_binary(preset), do: String.capitalize(preset)
  def label(%{name: name}), do: name
end
