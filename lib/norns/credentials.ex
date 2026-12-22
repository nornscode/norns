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

  require Logger

  alias Norns.Repo
  alias Norns.Connections.Vault
  alias Norns.Credentials.Credential
  alias Norns.Credentials.GitHubApp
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
      _ -> Repo.one(where(query, [c], c.name == ^to_string(ref) and is_nil(c.person)))
    end
  end

  @doc """
  The credentials named `names` that `agent_id`'s runs acting for `person`
  use, by name: the person's own where they have one, else the account's.
  """
  def for_person(account_id, agent_id, names, person) do
    from(c in Credential, where: c.account_id == ^account_id and c.name in ^names)
    |> where([c], is_nil(c.person) or c.person == ^(person || ""))
    |> Repo.all()
    |> Enum.filter(&usable_by?(&1, agent_id))
    |> Enum.group_by(& &1.name)
    |> Map.new(fn {name, found} -> {name, Enum.find(found, &(&1.person != nil)) || hd(found)} end)
  end

  @doc "The credentials of people whose ids start with `prefix` (an app's key name and a colon)."
  def list_people_credentials(account_id, prefix) do
    pattern = String.replace(prefix, ~r/[\\%_]/, "\\\\\\0") <> "%"
    from(c in Credential, where: c.account_id == ^account_id and like(c.person, ^pattern), order_by: [c.name, c.person])
    |> Repo.all()
  end

  defp scope(query, :all), do: query
  defp scope(query, ids) when is_list(ids), do: where(query, [c], c.agent_id in ^ids)

  @doc """
  Create a credential. `secret` is a string, encrypted at rest; leave it out
  for an OAuth credential (`oauth_provider`). A `kind: "github_app"`
  credential's secret is the App's private key (PEM), and `attrs` carries
  its `app_id`, kept encrypted beside it.
  """
  def create_credential(attrs, secret \\ nil) do
    %Credential{}
    |> Credential.changeset(attrs)
    |> put_secret(secret, app_id(attrs, nil))
    |> require_secret_or_provider()
    |> Repo.insert()
  end

  @doc """
  Change hosts or which Agents may use it, or rotate the secret (a non-nil `secret`). A GitHub
  App's key keeps its `app_id` unless `attrs` names a new one.
  """
  def update_credential(%Credential{} = credential, attrs, secret \\ nil) do
    credential
    |> Credential.changeset(attrs)
    |> put_secret(secret, app_id(attrs, credential))
    |> require_secret_or_provider()
    |> Repo.update()
    |> tap(fn _ -> GitHubApp.clear_cache() end)
  end

  defp app_id(attrs, credential) do
    case attrs["app_id"] || attrs[:app_id] do
      id when id not in [nil, ""] -> to_string(id) |> String.trim()
      _ -> stored_app_id(credential)
    end
  end

  defp stored_app_id(%Credential{secret: encrypted}) when is_binary(encrypted) do
    case Vault.decrypt(encrypted) do
      {:ok, %{"app_id" => id}} -> id
      _ -> nil
    end
  end

  defp stored_app_id(_), do: nil

  @doc "Delete a credential. Its stand-ins stop working on their next request."
  def delete_credential(%Credential{} = credential) do
    GitHubApp.clear_cache()
    Repo.delete(credential)
  end

  defp put_secret(changeset, nil, _app_id), do: changeset

  defp put_secret(changeset, secret, app_id) when is_binary(secret) and secret != "" do
    if Ecto.Changeset.get_field(changeset, :kind) == "github_app" do
      put_github_app_key(changeset, secret, app_id)
    else
      Ecto.Changeset.put_change(changeset, :secret, Vault.encrypt(%{"secret" => secret}))
    end
  end

  defp put_secret(changeset, _, _),
    do: Ecto.Changeset.add_error(changeset, :secret, "must be a non-empty string")

  defp put_github_app_key(changeset, pem, app_id) do
    cond do
      not (is_binary(app_id) and Regex.match?(~r/\A\d+\z/, app_id)) ->
        Ecto.Changeset.add_error(changeset, :app_id, "is the GitHub App's numeric ID")

      not GitHubApp.valid_key?(pem) ->
        Ecto.Changeset.add_error(changeset, :secret, "is not a private key (paste the App's .pem file)")

      true ->
        Ecto.Changeset.put_change(changeset, :secret, Vault.encrypt(%{"secret" => pem, "app_id" => app_id}))
    end
  end

  defp require_secret_or_provider(changeset) do
    secret? = Ecto.Changeset.get_field(changeset, :secret) != nil
    provider? = Ecto.Changeset.get_field(changeset, :oauth_provider) != nil

    cond do
      Keyword.has_key?(changeset.errors, :secret) or Keyword.has_key?(changeset.errors, :app_id) -> changeset
      secret? and provider? -> Ecto.Changeset.add_error(changeset, :secret, "an OAuth credential takes no secret")
      secret? or provider? -> changeset
      true -> Ecto.Changeset.add_error(changeset, :secret, "can't be blank (or set oauth_provider)")
    end
  end

  @doc """
  Whether `agent_id`'s subagents may use the credential: it is that Agent's,
  shared with it, or for every Agent. Naming it in a definition is not enough.
  """
  def usable_by?(%Credential{every_agent: true}, _agent_id), do: true
  def usable_by?(%Credential{}, nil), do: false
  def usable_by?(%Credential{agent_id: id, shared_with: ids}, agent_id), do: id == agent_id or agent_id in ids

  # ------------------------------------------------------------ stand-ins

  @doc """
  The stand-ins for a tool task: `%{name => "nst_..."}` for each of `names`
  that exists and the task's Agent may use. Names that don't are left out,
  so the tool sees the credential as not configured.
  """
  def stand_ins(_account_id, _agent_id, [], _task), do: %{}

  def stand_ins(account_id, agent_id, names, task) when is_list(names) do
    person = person_id(task[:caller], task[:owners] || [])

    account_id
    |> for_person(agent_id, names, person)
    |> Map.new(fn {_name, credential} ->
      claims =
        %{
          "c" => credential.id,
          "a" => account_id,
          "g" => agent_id,
          "r" => task[:run_id],
          "t" => task[:task_id],
          "p" => person
        }
        |> put_scope(credential, task[:settings])

      {credential.name, @prefix <> Phoenix.Token.encrypt(NornsWeb.Endpoint, @salt, claims)}
    end)
  end

  @doc """
  A stand-in for an Agent's own model key (`Norns.Agents.ModelKeys`), for
  one LLM task of `run_id`. Marked `"m"` (the provider), so its use is not
  logged on the run at every step, as a tool's is.
  """
  def model_key_stand_in(%Credential{} = credential, account_id, agent_id, run_id, provider) do
    claims = %{"c" => credential.id, "a" => account_id, "g" => agent_id, "r" => run_id, "t" => nil, "p" => nil, "m" => provider}
    @prefix <> Phoenix.Token.encrypt(NornsWeb.Endpoint, @salt, claims)
  end

  @doc """
  Stand-ins for work an Agent's worker does outside any run: an owner's Send
  on a card, a mail watch, a webhook from the provider. `names` are
  credentials the Agent's live subagents name, and `person` is a `person:`
  owner of a subagent that names each of them (nil: the first such owner),
  so the worker reaches only the sign-ins its own definition already uses,
  and only its owners'.

  `{:ok, %{"person" => id, "stand_ins" => %{name => "nst_..."}}}`, or
  `{:error, reason, name_or_nil}` with reason `:not_used` (no live subagent
  of the Agent names it, or the credential is not the Agent's),
  `:no_owner` (no person owns a subagent that names it) or `:not_owner`.
  Nothing is recorded on a run: there is none.
  """
  def outside_run_stand_ins(account_id, agent_id, names, person \\ nil)

  def outside_run_stand_ins(_account_id, _agent_id, [], _person), do: {:error, :not_used, nil}

  def outside_run_stand_ins(account_id, agent_id, names, person) when is_list(names) do
    names = Enum.uniq(names)
    owners = owners_by_credential(account_id, agent_id)

    with :ok <- all_named(names, owners),
         {:ok, person} <- outside_person(names, owners, person),
         credentials = for_person(account_id, agent_id, names, person),
         :ok <- all_named(names, credentials) do
      stand_ins =
        Map.new(names, fn name ->
          claims = %{"c" => credentials[name].id, "a" => account_id, "g" => agent_id, "r" => nil, "t" => nil, "p" => person}
          {name, @prefix <> Phoenix.Token.encrypt(NornsWeb.Endpoint, @salt, put_scope(claims, credentials[name], nil))}
        end)

      {:ok, %{"person" => person, "stand_ins" => stand_ins}}
    end
  end

  # %{credential name => [person ids owning a live subagent that names it]}
  defp owners_by_credential(account_id, agent_id) do
    from(s in Norns.Subagents.Subagent,
      where: s.account_id == ^account_id and s.agent_id == ^agent_id and is_nil(s.archived_at),
      order_by: s.id,
      select: s.model_config
    )
    |> Repo.all()
    |> Enum.flat_map(fn config ->
      config = config || %{}
      people = for "person:" <> id <- Norns.Subagents.CallerPolicy.from_config(config).owners, do: id
      for name <- Norns.Subagents.ToolPolicy.from_config(config).credentials, do: {name, people}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {name, people} -> {name, people |> List.flatten() |> Enum.uniq()} end)
  end

  # Every name is a key of `map`: named by a live subagent (owners), or a
  # credential the Agent may use.
  defp all_named(names, map) do
    case Enum.find(names, &(not Map.has_key?(map, &1))) do
      nil -> :ok
      name -> {:error, :not_used, name}
    end
  end

  defp outside_person(names, owners, nil) do
    [first | rest] = names

    case Enum.find(owners[first], fn p -> Enum.all?(rest, &(p in owners[&1])) end) do
      nil -> {:error, :no_owner, first}
      person -> {:ok, person}
    end
  end

  defp outside_person(names, owners, person) do
    case Enum.find(names, &(person not in owners[&1])) do
      nil -> {:ok, person}
      name -> {:error, :not_owner, name}
    end
  end

  # A GitHub App credential reaches only the repositories in the tool's pack
  # settings (`settings.repos`, set by the subagent's definition), so they
  # ride in the stand-in. None: the gateway refuses every request.
  defp put_scope(claims, %Credential{kind: "github_app"}, settings) when is_map(settings),
    do: Map.put(claims, "s", GitHubApp.scope(settings))

  defp put_scope(claims, %Credential{kind: "github_app"}, _settings), do: Map.put(claims, "s", [])
  defp put_scope(claims, _credential, _settings), do: claims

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
  takes effect at once. `opts`: `account` (an OAuth account), and `path` and
  `query` (the request's, which a GitHub App credential mints its token for).

  Returns `{:ok, secret, credential, claims}` or `{:error, reason, detail}`
  where `detail` is a map safe to return to the tool (an OAuth sign-in link,
  for one).
  """
  def resolve(stand_in, host, opts \\ []) do
    with {:ok, claims} <- verify_stand_in(stand_in),
         %Credential{} = credential <- Repo.get(Credential, claims["c"]) || {:error, :unknown_credential},
         true <- credential.account_id == claims["a"] || {:error, :unknown_credential},
         true <- credential.person in [nil, claims["p"]] || {:error, :unknown_credential},
         true <- usable_by?(credential, claims["g"]) || {:error, :unknown_credential},
         true <- host in credential.hosts || {:error, :host_not_allowed},
         {:ok, secret} <- secret(credential, claims, opts) do
      {:ok, secret, credential, claims}
    else
      {:error, reason} -> {:error, reason, %{}}
      {:error, reason, detail} -> {:error, reason, detail}
    end
  end

  defp secret(%Credential{kind: "github_app", oauth_provider: nil, secret: encrypted} = credential, claims, opts) do
    case Vault.decrypt(encrypted) do
      {:ok, %{"secret" => pem, "app_id" => app_id}} ->
        GitHubApp.token(credential.id, app_id, pem, claims["s"] || [], opts[:path] || "", opts[:query] || "")

      _ ->
        {:error, :undecryptable}
    end
  end

  defp secret(%Credential{oauth_provider: nil, secret: encrypted}, _claims, _opts) do
    case Vault.decrypt(encrypted) do
      {:ok, %{"secret" => secret}} when is_binary(secret) -> {:ok, secret}
      _ -> {:error, :undecryptable}
    end
  end

  defp secret(%Credential{oauth_provider: _}, %{"p" => nil}, _opts), do: {:error, :no_person}

  # An OAuth grant is a person's, within the Agent whose run made the call.
  # `account` picks one of that person's accounts there (an email); nil is
  # their default.
  defp secret(%Credential{oauth_provider: provider} = credential, %{"p" => person} = claims, opts) do
    account = opts[:account]
    oauth = Application.get_env(:norns, :oauth_tokens, Norns.OAuth)

    if Code.ensure_loaded?(oauth) and function_exported?(oauth, :token_for, 5) do
      case oauth.token_for(credential.account_id, claims["g"], provider, person, account) do
        {:ok, token} when is_binary(token) -> {:ok, token}
        {:ok, %{"access_token" => token}} -> {:ok, token}
        {:error, :not_connected, link} -> {:error, :not_connected, %{"connect_url" => link}}
        {:error, :sign_in_expired, link} -> {:error, :sign_in_expired, %{"connect_url" => link}}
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

  # A model call on the Agent's own key: the run already logs every model
  # call (llm_response, with `own_key`); one more event per step says nothing.
  defp record_event(%{"m" => provider}, attrs) when is_binary(provider) and not is_map_key(attrs, "denied"), do: :ok

  defp record_event(%{"r" => run_id, "a" => account_id} = claims, attrs) when is_integer(run_id) do
    case Repo.get(Norns.Runs.Run, run_id) do
      %{account_id: ^account_id} = run ->
        payload = attrs |> Map.put("task_id", claims["t"]) |> reject_nil()
        Runs.append_event(run, %{event_type: "credential_used", source: "system", payload: payload})

      _ ->
        :ok
    end
  end

  # Outside a run (`outside_run_stand_ins/4`) there is no run to record on;
  # the log still says who used what.
  defp record_event(%{"r" => nil, "g" => agent_id, "p" => person}, attrs) do
    Logger.info(
      "credential used outside a run: agent=#{agent_id} person=#{person} " <>
        Enum.map_join(Map.take(attrs, ["credential", "method", "host", "path", "status", "denied"]), " ", fn {k, v} -> "#{k}=#{v}" end)
    )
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
  `%{name => [{subagent name, agent_id}]}`. A subagent of an Agent the
  credential is not for gets no stand-in; `usable_by?/2` tells them apart.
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
