defmodule NornsWeb.CredentialController do
  @moduledoc """
  Credentials: secrets tools use through the gateway without seeing them
  (`Norns.Credentials`). The secret is write-only: a create or update may set
  it under `secret`; responses say only whether one is set.
  """

  use NornsWeb, :controller

  alias Norns.Credentials
  alias Norns.Credentials.Credential

  def index(conn, _params) do
    data =
      conn.assigns.current_account.id
      |> Credentials.list_credentials(NornsWeb.AgentScope.agents(conn))
      |> Enum.map(&credential_json/1)

    json(conn, %{data: data})
  end

  def create(conn, params) do
    with {:ok, agent_id} <- credential_agent(conn, params) do
      attrs =
        params
        |> Map.take(["name", "hosts", "oauth_provider", "kind", "app_id"])
        |> Map.merge(%{"account_id" => conn.assigns.current_account.id, "agent_id" => agent_id})

      case Credentials.create_credential(attrs, params["secret"]) do
        {:ok, credential} -> conn |> put_status(201) |> json(%{data: credential_json(credential)})
        {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      {:error, message} -> conn |> put_status(422) |> json(%{error: %{agent: [message]}})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, credential} <- fetch(conn, id), do: json(conn, %{data: credential_json(credential)})
  end

  @doc "Change `hosts`, or rotate the secret with a new `secret`. Takes effect on the next call."
  def update(conn, %{"id" => id} = params) do
    with {:ok, credential} <- fetch(conn, id) do
      case Credentials.update_credential(credential, Map.take(params, ["hosts", "app_id"]), params["secret"]) do
        {:ok, credential} -> json(conn, %{data: credential_json(credential)})
        {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    end
  end

  @doc "Delete a credential: every stand-in for it stops working on its next request."
  def delete(conn, %{"id" => id}) do
    with {:ok, credential} <- fetch(conn, id) do
      {:ok, _} = Credentials.delete_credential(credential)
      send_resp(conn, 204, "")
    end
  end

  @doc """
  `POST /api/v2/credentials/stand-ins` `{"agent", "credentials": [names],
  "person"}`: stand-ins for work the Agent's worker does outside any run
  (`Norns.Credentials.outside_run_stand_ins/4`). `person` defaults to the
  first `person:` owner of a subagent that names them.
  """
  def stand_ins(conn, params) do
    names = List.wrap(params["credentials"]) |> Enum.filter(&is_binary/1)
    person = if is_binary(params["person"]) and params["person"] != "", do: params["person"]

    with {:ok, agent} <- NornsWeb.AgentScope.agent_for_create(conn, params),
         {:ok, data} <-
           Norns.Credentials.outside_run_stand_ins(conn.assigns.current_account.id, agent.id, names, person) do
      json(conn, %{data: Map.merge(data, %{"agent_id" => agent.id, "expires_in" => 300})})
    else
      {:error, message} when is_binary(message) ->
        conn |> put_status(422) |> json(%{error: %{agent: [message]}})

      {:error, reason, name} ->
        message =
          case reason do
            :not_used -> "no live subagent of this agent names credential #{inspect(name)}"
            :no_owner -> "no person owns a subagent that names credential #{inspect(name)}"
            :not_owner -> "that person doesn't own a subagent that names credential #{inspect(name)}"
          end

        conn |> put_status(422) |> json(%{error: %{credentials: [message]}})
    end
  end

  # A key over every agent may leave the agent out: any Agent may then use
  # the credential. A narrower key's credential belongs to one of its agents.
  defp credential_agent(conn, params) do
    named? =
      Map.get(params, "agent") not in [nil, ""] or Map.get(params, "agent_id") not in [nil, ""]

    if NornsWeb.AgentScope.agents(conn) == :all and not named? do
      {:ok, nil}
    else
      with {:ok, agent} <- NornsWeb.AgentScope.agent_for_create(conn, params), do: {:ok, agent.id}
    end
  end

  defp fetch(conn, id) do
    case Credentials.get_credential(conn.assigns.current_account.id, id, NornsWeb.AgentScope.agents(conn)) do
      nil -> {:error, :not_found}
      credential -> {:ok, credential}
    end
  end

  def credential_json(%Credential{} = c) do
    %{
      id: c.id,
      name: c.name,
      kind: Credential.kind(c),
      agent_id: c.agent_id,
      hosts: c.hosts,
      oauth_provider: c.oauth_provider,
      secret_set: c.secret != nil,
      last_used_at: c.last_used_at,
      inserted_at: c.inserted_at,
      updated_at: c.updated_at
    }
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  def action(conn, _) do
    case apply(__MODULE__, action_name(conn), [conn, conn.params]) do
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
      conn -> conn
    end
  end
end
