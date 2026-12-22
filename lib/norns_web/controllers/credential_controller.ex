defmodule NornsWeb.CredentialController do
  @moduledoc """
  Credentials: secrets tools use through the gateway without seeing them
  (`Norns.Credentials`). The secret is write-only: a create or update may set
  it under `secret`; responses say only whether one is set.

  `agent` makes it one Agent's. `agents` (a key over every agent only) shares
  it: a list of ids or slugs, or `"all"` for every Agent, later ones included.
  """

  use NornsWeb, :controller

  alias Norns.Credentials
  alias Norns.Credentials.Credential

  def index(conn, _params) do
    account_id = conn.assigns.current_account.id

    people =
      case people_prefix(conn) do
        nil -> []
        prefix -> Credentials.list_people_credentials(account_id, prefix)
      end

    data =
      (Credentials.list_credentials(account_id, NornsWeb.AgentScope.agents(conn)) ++ people)
      |> Enum.uniq_by(& &1.id)
      |> Enum.map(&credential_json/1)

    json(conn, %{data: data})
  end

  def create(conn, params) do
    with {:ok, person} <- credential_person(conn, params),
         {:ok, sharing} <- sharing(conn, params),
         {:ok, agent_id} <- credential_agent(conn, params, sharing) do
      attrs =
        params
        |> Map.take(["name", "hosts", "oauth_provider", "kind", "app_id"])
        |> Map.merge(%{"account_id" => conn.assigns.current_account.id, "agent_id" => agent_id, "person" => person})
        |> Map.merge(sharing)

      case Credentials.create_credential(attrs, params["secret"]) do
        {:ok, credential} -> conn |> put_status(201) |> json(%{data: credential_json(credential)})
        {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      {:error, :person_not_allowed} ->
        conn
        |> put_status(403)
        |> json(%{error: "forbidden", reason: "this key may not add a person's credential; it needs acts_for_people"})

      {:error, :bad_person} ->
        conn |> put_status(422) |> json(%{error: %{person: ["must be a non-empty string"]}})

      error ->
        agents_error(conn, error)
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, credential} <- fetch(conn, id), do: json(conn, %{data: credential_json(credential)})
  end

  @doc "Change `hosts` or `agents`, or rotate the secret with a new `secret`. Takes effect on the next call."
  def update(conn, %{"id" => id} = params) do
    with {:ok, credential} <- fetch(conn, id),
         {:sharing, {:ok, sharing}} <- {:sharing, sharing(conn, params)} do
      attrs = params |> Map.take(["hosts", "app_id"]) |> Map.merge(sharing)

      case Credentials.update_credential(credential, attrs, params["secret"]) do
        {:ok, credential} -> json(conn, %{data: credential_json(credential)})
        {:error, changeset} -> conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      {:sharing, error} -> agents_error(conn, error)
      error -> error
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

  # Whose credential this is, if one person's. An app's key that acts for
  # people names its own users, so the id is "<key name>:<their id>", the
  # same as the caller of the runs it starts for them. A key over every
  # agent may name any person id as it is.
  defp credential_person(conn, params) do
    case Map.get(params, "person") do
      nil -> {:ok, nil}
      "" -> {:error, :bad_person}
      id when not is_binary(id) -> {:error, :bad_person}
      id ->
        cond do
          conn.assigns[:acts_for_people] -> {:ok, "#{conn.assigns.api_key_name}:#{id}"}
          NornsWeb.AgentScope.agents(conn) == :all -> {:ok, id}
          true -> {:error, :person_not_allowed}
        end
    end
  end

  # The key-name prefix of the people an app's key acts for, or nil.
  defp people_prefix(conn), do: if(conn.assigns[:acts_for_people], do: "#{conn.assigns.api_key_name}:")

  # Who else may use it, from `agents`: `%{}` when left out.
  defp sharing(conn, params) do
    account_id = conn.assigns.current_account.id

    case Map.fetch(params, "agents") do
      :error ->
        {:ok, %{}}

      {:ok, agents} ->
        cond do
          NornsWeb.AgentScope.agents(conn) != :all -> {:error, :sharing_not_allowed}
          agents == "all" -> {:ok, %{"every_agent" => true, "shared_with" => []}}
          is_list(agents) -> shared_with(account_id, agents)
          true -> {:error, :bad_agents, "must be a list of agents, or \"all\""}
        end
    end
  end

  defp shared_with(account_id, refs) do
    found = Enum.map(refs, &Norns.Agents.resolve(account_id, &1))

    case Enum.find_index(found, &is_nil/1) do
      nil -> {:ok, %{"every_agent" => false, "shared_with" => Enum.map(found, & &1.id)}}
      at -> {:error, :bad_agents, "no agent #{inspect(Enum.at(refs, at))}"}
    end
  end

  # The one Agent it belongs to. A shared credential needs none; any other
  # must say, so that no credential is open to every Agent by accident.
  defp credential_agent(conn, params, sharing) do
    named? = Enum.any?(["agent", "agent_id"], &(Map.get(params, &1) not in [nil, ""]))

    cond do
      not named? and sharing != %{} ->
        {:ok, nil}

      not named? and NornsWeb.AgentScope.agents(conn) == :all ->
        {:error, "is required: name the agent that may use it, or share it with `agents` (a list, or \"all\")"}

      true ->
        with {:ok, agent} <- NornsWeb.AgentScope.agent_for_create(conn, params), do: {:ok, agent.id}
    end
  end

  defp agents_error(conn, {:error, :sharing_not_allowed}) do
    conn
    |> put_status(403)
    |> json(%{error: "forbidden", reason: "sharing a credential between agents takes a key over every agent"})
  end

  defp agents_error(conn, {:error, :bad_agents, message}),
    do: conn |> put_status(422) |> json(%{error: %{agents: [message]}})

  defp agents_error(conn, {:error, message}) when is_binary(message),
    do: conn |> put_status(422) |> json(%{error: %{agent: [message]}})

  # By id or name within the key's agents; an app's key also reaches its
  # people's credentials, by id.
  defp fetch(conn, id) do
    account_id = conn.assigns.current_account.id

    case Credentials.get_credential(account_id, id, NornsWeb.AgentScope.agents(conn)) do
      nil ->
        with prefix when is_binary(prefix) <- people_prefix(conn),
             %Credential{person: person} = credential <- Credentials.get_credential(account_id, id),
             true <- is_binary(person) and String.starts_with?(person, prefix) do
          {:ok, credential}
        else
          _ -> {:error, :not_found}
        end

      credential ->
        {:ok, credential}
    end
  end

  def credential_json(%Credential{} = c) do
    %{
      id: c.id,
      name: c.name,
      kind: Credential.kind(c),
      agent_id: c.agent_id,
      agents: if(c.every_agent, do: "all", else: Enum.uniq(List.wrap(c.agent_id) ++ c.shared_with)),
      person: c.person,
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
