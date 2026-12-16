defmodule NornsWeb.OAuthProviderController do
  @moduledoc """
  OAuth apps for personal sign-ins (`Norns.OAuth`), and the grants people
  made with them. `client_secret` is write-only.
  """

  use NornsWeb, :controller

  alias Norns.OAuth

  def index(conn, _params) do
    data =
      conn.assigns.current_account.id
      |> OAuth.list_providers(NornsWeb.AgentScope.agents(conn))
      |> Enum.map(&provider_json/1)

    json(conn, %{data: data})
  end

  def create(conn, params) do
    account = conn.assigns.current_account

    with {:ok, agent_id} <- provider_agent(conn, params) do
      attrs =
        params
        |> Map.take([
          "name",
          "preset",
          "authorize_url",
          "token_url",
          "userinfo_url",
          "client_id",
          "scopes",
          "auth_params"
        ])
        |> Map.merge(%{"account_id" => account.id, "agent_id" => agent_id})
        |> Map.put_new_lazy("name", fn -> params["preset"] end)

      case OAuth.create_provider(attrs, params["client_secret"]) do
        {:ok, provider} -> conn |> put_status(201) |> json(%{data: provider_json(provider)})
        {:error, changeset} -> conn |> put_status(422) |> json(%{error: errors(changeset)})
      end
    else
      {:error, message} -> conn |> put_status(422) |> json(%{error: %{agent: [message]}})
    end
  end

  def show(conn, %{"id" => id}) do
    case fetch(conn, id) do
      nil -> not_found(conn)
      provider -> json(conn, %{data: provider_json(provider)})
    end
  end

  def update(conn, %{"id" => id} = params) do
    case fetch(conn, id) do
      nil ->
        not_found(conn)

      provider ->
        attrs =
          Map.take(params, [
            "name",
            "authorize_url",
            "token_url",
            "userinfo_url",
            "client_id",
            "scopes",
            "auth_params"
          ])

        case OAuth.update_provider(provider, attrs, params["client_secret"]) do
          {:ok, provider} -> json(conn, %{data: provider_json(provider)})
          {:error, changeset} -> conn |> put_status(422) |> json(%{error: errors(changeset)})
        end
    end
  end

  def delete(conn, %{"id" => id}) do
    case fetch(conn, id) do
      nil ->
        not_found(conn)

      provider ->
        {:ok, _} = OAuth.delete_provider(provider)
        send_resp(conn, 204, "")
    end
  end

  def grants(conn, _params) do
    data =
      conn.assigns.current_account.id
      |> OAuth.list_grants(NornsWeb.AgentScope.agents(conn))
      |> Enum.map(&grant_json/1)

    json(conn, %{data: data})
  end

  def revoke_grant(conn, %{"id" => id}) do
    case OAuth.get_grant(conn.assigns.current_account.id, id, NornsWeb.AgentScope.agents(conn)) do
      nil ->
        not_found(conn)

      grant ->
        {:ok, _} = OAuth.revoke_grant(grant)
        send_resp(conn, 204, "")
    end
  end

  # A key over every agent may leave the agent out: every Agent may then use
  # the app. A narrower key's app belongs to one of its agents.
  defp provider_agent(conn, params) do
    named? =
      Map.get(params, "agent") not in [nil, ""] or Map.get(params, "agent_id") not in [nil, ""]

    if NornsWeb.AgentScope.agents(conn) == :all and not named? do
      {:ok, nil}
    else
      with {:ok, agent} <- NornsWeb.AgentScope.agent_for_create(conn, params), do: {:ok, agent.id}
    end
  end

  defp fetch(conn, id),
    do: OAuth.get_provider(conn.assigns.current_account.id, id, NornsWeb.AgentScope.agents(conn))

  defp not_found(conn), do: conn |> put_status(404) |> json(%{error: "not found"})

  def provider_json(p) do
    %{
      id: p.id,
      name: p.name,
      preset: p.preset,
      agent_id: p.agent_id,
      authorize_url: p.authorize_url,
      token_url: p.token_url,
      userinfo_url: p.userinfo_url,
      client_id: p.client_id,
      client_secret_set: not is_nil(p.client_secret),
      scopes: p.scopes,
      auth_params: p.auth_params,
      redirect_uri: OAuth.redirect_uri(),
      inserted_at: p.inserted_at,
      updated_at: p.updated_at
    }
  end

  def grant_json(g) do
    %{
      id: g.id,
      provider: g.provider.name,
      agent: g.agent.slug,
      agent_id: g.agent_id,
      person_id: g.person_id,
      person_name: g.person_name,
      identity: g.identity,
      scopes: g.scopes,
      status: g.status,
      status_detail: g.status_detail,
      expires_at: g.expires_at,
      last_used_at: g.last_used_at,
      inserted_at: g.inserted_at,
      updated_at: g.updated_at
    }
  end

  defp errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end
end
