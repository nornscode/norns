defmodule Norns.Credentials do
  @moduledoc """
  Credentials: secrets a tool uses without ever holding them. See
  `docs/credentials.md`.

  A subagent names the credentials its tools may use
  (`model_config.tools.credentials`, `Norns.Subagents.ToolPolicy`). Each tool
  task it dispatches carries a **stand-in** per credential: an encrypted,
  short-lived token naming the credential, run, task and caller. The tool puts
  the stand-in where the secret would go and sends the request through the
  gateway (`NornsWeb.GatewayController`), which swaps the real secret in for
  the credential's hosts only and records the call on the run.

  Nothing a worker sees is worth stealing: a stand-in expires with the task,
  works only against the credential's hosts, and stops working the moment the
  credential is deleted or rotated.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Connections.Vault
  alias Norns.Credentials.Credential
  alias Norns.Runs

  @prefix "nst_"
  @salt "norns credential stand-in"
  # A tool task times out after five minutes; a little slack for the last
  # request it makes.
  @max_age 330

  # ------------------------------------------------------------------ CRUD

  def list_credentials(account_id, agents \\ :all) do
    from(c in Credential, where: c.account_id == ^account_id, order_by: c.name)
    |> scope(agents)
    |> Repo.all()
  end

  @doc "A credential by id or name, within `agents` scope."
  def get_credential(account_id, ref, agents \\ :all) do
    query = from(c in Credential, where: c.account_id == ^account_id) |> scope(agents)

    case Integer.parse(to_string(ref)) do
      {id, ""} -> Repo.one(where(query, [c], c.id == ^id))
      _ -> Repo.one(where(query, [c], c.name == ^to_string(ref)))
    end
  end

  defp scope(query, :all), do: query
  defp scope(query, ids) when is_list(ids), do: where(query, [c], c.agent_id in ^ids)

  @doc """
  Create a credential. `secret` is a string, encrypted at rest; leave it out
  for an OAuth credential (`oauth_provider`).
  """
  def create_credential(attrs, secret \\ nil) do
    %Credential{}
    |> Credential.changeset(attrs)
    |> put_secret(secret)
    |> require_secret_or_provider()
    |> Repo.insert()
  end

  @doc "Change hosts or agent, or rotate the secret (a non-nil `secret`)."
  def update_credential(%Credential{} = credential, attrs, secret \\ nil) do
    credential
    |> Credential.changeset(attrs)
    |> put_secret(secret)
    |> require_secret_or_provider()
    |> Repo.update()
  end

  @doc "Delete a credential. Its stand-ins stop working on their next request."
  def delete_credential(%Credential{} = credential), do: Repo.delete(credential)

  defp put_secret(changeset, nil), do: changeset

  defp put_secret(changeset, secret) when is_binary(secret) and secret != "",
    do: Ecto.Changeset.put_change(changeset, :secret, Vault.encrypt(%{"secret" => secret}))

  defp put_secret(changeset, _),
    do: Ecto.Changeset.add_error(changeset, :secret, "must be a non-empty string")

  defp require_secret_or_provider(changeset) do
    secret? = Ecto.Changeset.get_field(changeset, :secret) != nil
    provider? = Ecto.Changeset.get_field(changeset, :oauth_provider) != nil

    cond do
      secret? and provider? -> Ecto.Changeset.add_error(changeset, :secret, "an OAuth credential takes no secret")
      secret? or provider? -> changeset
      true -> Ecto.Changeset.add_error(changeset, :secret, "can't be blank (or set oauth_provider)")
    end
  end

  def usable_by?(%Credential{agent_id: nil}, _agent_id), do: true
  def usable_by?(%Credential{agent_id: id}, agent_id), do: id == agent_id

  # ------------------------------------------------------------ stand-ins

  @doc """
  The stand-ins for a tool task: `%{name => "nst_..."}` for each of `names`
  that exists and the task's Agent may use. Names that don't are left out,
  so the tool sees the credential as not configured.
  """
  def stand_ins(_account_id, _agent_id, [], _task), do: %{}

  def stand_ins(account_id, agent_id, names, task) when is_list(names) do
    person = person_id(task[:caller], task[:owners] || [])

    from(c in Credential, where: c.account_id == ^account_id and c.name in ^names)
    |> Repo.all()
    |> Enum.filter(&usable_by?(&1, agent_id))
    |> Map.new(fn credential ->
      claims = %{
        "c" => credential.id,
        "a" => account_id,
        "g" => agent_id,
        "r" => task[:run_id],
        "t" => task[:task_id],
        "p" => person
      }

      {credential.name, @prefix <> Phoenix.Token.encrypt(NornsWeb.Endpoint, @salt, claims)}
    end)
  end

  # Whose sign-in an OAuth credential uses: the person the run acts for, or
  # for a run with no person behind it, the subagent's first `person:` owner.
  defp person_id(caller, owners) do
    case Norns.OAuth.person_for(caller, owners) do
      %{"id" => id} -> id
      nil -> nil
    end
  end

  @doc "Every stand-in in `text`."
  def find_stand_ins(text) when is_binary(text),
    do: ~r/#{@prefix}[A-Za-z0-9_\-\.]+/ |> Regex.scan(text) |> List.flatten()

  @doc "The claims of a stand-in this Norns made, if it has not expired."
  def verify_stand_in(@prefix <> token) do
    case Phoenix.Token.decrypt(NornsWeb.Endpoint, @salt, token, max_age: @max_age) do
      {:ok, claims} -> {:ok, claims}
      {:error, :expired} -> {:error, :expired}
      {:error, _} -> {:error, :invalid}
    end
  end

  def verify_stand_in(_), do: {:error, :invalid}

  @doc """
  The secret a stand-in stands for, on a request to `host`. Checked on every
  call, so a deleted or rotated credential, or a host taken off its list,
  takes effect at once.

  Returns `{:ok, secret, credential, claims}` or `{:error, reason, detail}`
  where `detail` is a map safe to return to the tool (an OAuth sign-in link,
  for one).
  """
  def resolve(stand_in, host, opts \\ []) do
    with {:ok, claims} <- verify_stand_in(stand_in),
         %Credential{} = credential <- Repo.get(Credential, claims["c"]) || {:error, :unknown_credential},
         true <- credential.account_id == claims["a"] || {:error, :unknown_credential},
         true <- host in credential.hosts || {:error, :host_not_allowed},
         {:ok, secret} <- secret(credential, claims, opts[:account]) do
      {:ok, secret, credential, claims}
    else
      {:error, reason} -> {:error, reason, %{}}
      {:error, reason, detail} -> {:error, reason, detail}
    end
  end

  defp secret(%Credential{oauth_provider: nil, secret: encrypted}, _claims, _account) do
    case Vault.decrypt(encrypted) do
      {:ok, %{"secret" => secret}} when is_binary(secret) -> {:ok, secret}
      _ -> {:error, :undecryptable}
    end
  end

  defp secret(%Credential{oauth_provider: _}, %{"p" => nil}, _account), do: {:error, :no_person}

  # An OAuth grant is a person's, within the Agent whose run made the call.
  # `account` picks one of that person's accounts there (an email); nil is
  # their default.
  defp secret(%Credential{oauth_provider: provider} = credential, %{"p" => person} = claims, account) do
    oauth = Application.get_env(:norns, :oauth_tokens, Norns.OAuth)

    if Code.ensure_loaded?(oauth) and function_exported?(oauth, :token_for, 5) do
      case oauth.token_for(credential.account_id, claims["g"], provider, person, account) do
        {:ok, token} when is_binary(token) -> {:ok, token}
        {:ok, %{"access_token" => token}} -> {:ok, token}
        {:error, :not_connected, link} -> {:error, :not_connected, %{"connect_url" => link}}
        {:error, reason} when is_atom(reason) -> {:error, reason}
        _ -> {:error, :oauth_failed}
      end
    else
      {:error, :oauth_unavailable}
    end
  end

  @doc """
  The accounts the person behind an OAuth credential's stand-in has signed
  in, and a link to add another: `{:ok, %{"credential", "accounts",
  "connect_url"}}`. For a tool to list them and say which to use.
  """
  def accounts(stand_in) do
    with {:ok, claims} <- verify_stand_in(stand_in),
         %Credential{} = credential <- Repo.get(Credential, claims["c"]) || {:error, :unknown_credential},
         true <- credential.account_id == claims["a"] || {:error, :unknown_credential},
         provider_name when is_binary(provider_name) <- credential.oauth_provider || {:error, :not_oauth},
         person when is_binary(person) <- claims["p"] || {:error, :no_person},
         {:ok, accounts} <- Norns.OAuth.accounts(claims["a"], claims["g"], provider_name, person) do
      provider = Norns.OAuth.provider_for(claims["a"], claims["g"], provider_name)

      {:ok,
       %{
         "credential" => credential.name,
         "accounts" => accounts,
         "connect_url" => Norns.OAuth.sign_in_link(claims["a"], claims["g"], provider, %{"id" => person})
       }}
    end
  end

  # ------------------------------------------------------------------ audit

  @doc """
  Record a gateway call on the run that made it, as a `credential_used`
  event, and touch the credential's `last_used_at`. `attrs` carries
  `credential`, `method`, `host`, `path`, and `status` or `denied`.
  """
  def record_use(claims, %Credential{} = credential, attrs) do
    now = DateTime.utc_now()
    from(c in Credential, where: c.id == ^credential.id) |> Repo.update_all(set: [last_used_at: now])
    record_event(claims, Map.put(attrs, "credential", credential.name))
  end

  @doc "Record a refused call where the run is known."
  def record_denied(claims, attrs), do: record_event(claims, attrs)

  defp record_event(%{"r" => run_id, "a" => account_id} = claims, attrs) when is_integer(run_id) do
    case Repo.get(Norns.Runs.Run, run_id) do
      %{account_id: ^account_id} = run ->
        payload = attrs |> Map.put("task_id", claims["t"]) |> reject_nil()
        Runs.append_event(run, %{event_type: "credential_used", source: "system", payload: payload})

      _ ->
        :ok
    end
  end

  defp record_event(_claims, _attrs), do: :ok

  @doc "The account's latest gateway calls, newest first: `credential_used` events with their run."
  def recent_uses(account_id, limit \\ 25) do
    from(e in Norns.Runs.RunEvent,
      where: e.account_id == ^account_id and e.event_type == "credential_used",
      order_by: [desc: e.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc """
  Which live subagents of the account name each credential:
  `%{name => [{subagent name, agent_id}]}`. A subagent of another Agent than
  the credential's gets no stand-in for it; `usable_by?/2` tells them apart.
  """
  def users(account_id) do
    from(s in Norns.Subagents.Subagent,
      where: s.account_id == ^account_id and is_nil(s.archived_at),
      order_by: s.name,
      select: {s.name, s.agent_id, s.model_config}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {name, agent_id, config} ->
      for credential <- Norns.Subagents.ToolPolicy.from_config(config || %{}).credentials,
          do: {credential, {name, agent_id}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp reject_nil(map), do: map |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()
end
