defmodule Norns.Accounts do
  @moduledoc "Account CRUD and API keys."


  import Ecto.Query

  alias Norns.Repo
  alias Norns.Accounts.{ApiKey, Account}

  def get_account!(id), do: Repo.get!(Account, id)

  def get_account_by_slug(slug), do: Repo.get_by(Account, slug: slug)

  def list_accounts, do: Repo.all(Account)

  @doc """
  Resolve a full-power token to its account: a value of the account's legacy
  `api_keys` map, or an `api` key over all agents.

  Every caller of this function (the dashboard session, the
  `NornsWeb.Plugs.Auth`-less paths) needs the account's full power, so a
  worker key or a key limited to some agents does not resolve here.
  `authenticate/1` is the lookup that accepts every key.
  """
  def get_account_by_api_key(token) when is_binary(token) do
    case authenticate(token) do
      {:ok, account, %ApiKey{} = key} -> if ApiKey.full?(key), do: {:ok, account}, else: :error
      :error -> :error
    end
  end

  def get_account_by_api_key(_token), do: :error

  @doc """
  Resolve a bearer token to its account and its key.

  `{:ok, account, nil}` is a legacy key from the account's `api_keys` map,
  with the account's full power; `{:ok, account, %ApiKey{}}` is a key from the
  table, whose scope the caller reads (`ApiKey.kind/1`, `ApiKey.agents/1`).
  """
  def authenticate(token) when is_binary(token) do
    hash = ApiKey.hash(token)

    case Repo.one(from k in ApiKey, where: k.token_hash == ^hash, preload: :account) do
      %ApiKey{account: account} = key -> {:ok, account, key}
      nil -> :error
    end
  end

  def authenticate(_token), do: :error

  @doc "The agent scope of an authenticated key: `nil` (a legacy account key) is `:all`."
  def agents_for(nil), do: :all
  def agents_for(%ApiKey{} = key) do
    if ApiKey.creator?(key), do: Norns.Agents.created_by(key.id), else: ApiKey.agents(key)
  end

  @doc """
  What a creator key may do beyond its agent scope (`ApiKey.creator?/1`):
  `%{key_id: id}`, or nil for any other key.
  """
  def creator_for(%ApiKey{} = key) do
    if ApiKey.creator?(key), do: %{key_id: key.id}
  end

  def creator_for(_key), do: nil

  @doc "Create an account, with its default agent."
  def create_account(attrs) do
    with {:ok, account} <- %Account{} |> Account.changeset(attrs) |> Repo.insert() do
      Norns.Agents.default_agent!(account.id)
      {:ok, account}
    end
  end

  @doc "Generate a random API key."
  def generate_api_key do
    "nrn_" <> (:crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false))
  end

  @doc "Find or create the default account."
  def ensure_default_account do
    case get_account_by_slug("default") do
      %Account{} = t ->
        {:ok, t}

      nil ->
        create_account(%{name: "Default", slug: "default"})
    end
  end

  # -- Keys --

  @doc """
  Issue a key. The token is on the returned struct and nowhere else
  afterwards; list and show never include it.

  A worker scope must name a gard of this account that is not destroyed: a
  key for a gard that cannot be claimed could never be used. An api scope
  over named agents must name agents of this account.

  `opts[:token]` sets the token instead of generating one: for a key whose
  value an operator already chose (`NORNS_DEFAULT_ACCOUNT_KEY`, setup).
  """
  def create_api_key(account_id, attrs, opts \\ []) do
    attrs =
      attrs
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("account_id", account_id)
      |> Map.update("scope", nil, &resolve_agent_slugs(account_id, &1))

    key =
      case Keyword.get(opts, :token) do
        nil -> %ApiKey{}
        token -> %ApiKey{token: token}
      end

    changeset = ApiKey.changeset(key, attrs)

    with %{valid?: true} <- changeset,
         :ok <- check_scope_target(account_id, Ecto.Changeset.get_change(changeset, :scope)) do
      Repo.insert(changeset)
    else
      %Ecto.Changeset{} = invalid -> {:error, invalid}
      {:error, message} -> {:error, Ecto.Changeset.add_error(changeset, :scope, message)}
    end
  end

  # An api scope may name agents by slug as well as id.
  defp resolve_agent_slugs(account_id, %{} = scope) do
    scope = Map.new(scope, fn {k, v} -> {to_string(k), v} end)

    case scope do
      %{"kind" => "api", "agents" => refs} when is_list(refs) ->
        Map.put(scope, "agents", Enum.map(refs, &agent_ref_to_id(account_id, &1)))

      _ ->
        scope
    end
  end

  defp resolve_agent_slugs(_account_id, scope), do: scope

  defp agent_ref_to_id(account_id, ref) when is_binary(ref) do
    case Integer.parse(ref) do
      {_id, ""} -> ref
      _ -> with %{id: id} <- Norns.Agents.get_agent_by_slug(account_id, ref), do: id
    end
  end

  defp agent_ref_to_id(_account_id, ref), do: ref

  @doc "Issue an api key over every agent: the account's full power."
  def create_admin_key(account_id, name, opts \\ []) do
    create_api_key(account_id, %{name: name, scope: %{"kind" => "api", "agents" => "all"}}, opts)
  end

  defp check_scope_target(account_id, %{"kind" => "worker", "gard_id" => gard_id}) do
    case Norns.Gards.get_gard(account_id, gard_id) do
      nil -> {:error, "gard not found"}
      %{status: "destroyed"} -> {:error, "gard is destroyed"}
      _gard -> :ok
    end
  end

  defp check_scope_target(account_id, %{"kind" => "api", "agents" => ids}) when is_list(ids) do
    found = account_id |> Norns.Agents.list_agents(ids) |> length()
    if found == length(ids), do: :ok, else: {:error, "agent not found"}
  end

  defp check_scope_target(_account_id, _scope), do: :ok

  def list_api_keys(account_id) do
    Repo.all(from k in ApiKey, where: k.account_id == ^account_id, order_by: k.id)
  end

  def get_api_key(account_id, name) when is_binary(name) do
    Repo.get_by(ApiKey, account_id: account_id, name: name)
  end

  @doc "Whether a key is still issued, with the same token. A revoked or replaced key's open connections check this before doing anything further."
  def api_key_live?(%ApiKey{id: id, token_hash: hash}) when is_binary(hash),
    do: Repo.exists?(from k in ApiKey, where: k.id == ^id and k.token_hash == ^hash)

  def api_key_live?(%ApiKey{id: id}), do: Repo.exists?(from k in ApiKey, where: k.id == ^id)

  @doc """
  Revoke a key by name. The next request on it is a 401. A worker connected
  on a worker key is told and its channel closes (`NornsWeb.WorkerChannel`), which fails its in-flight
  tasks through the ordinary disconnect path.
  """
  def revoke_api_key(account_id, name) do
    case get_api_key(account_id, name) do
      nil ->
        {:error, :not_found}

      key ->
        {:ok, _} = Repo.delete(key)
        broadcast_revoked(key)
        :ok
    end
  end

  @doc """
  Replace a key's token. The key keeps its name, scope and Agents; the old
  token stops working at once, and connections open on it are closed as for
  a revoke. Returns the key with the new token on it (shown once).
  """
  def rotate_api_key(account_id, name) do
    case get_api_key(account_id, name) do
      nil ->
        {:error, :not_found}

      key ->
        with {:ok, rotated} <- key |> ApiKey.rotate_changeset() |> Repo.update() do
          broadcast_revoked(key)
          {:ok, rotated}
        end
    end
  end

  @doc """
  Make a creator key for one of an app's users, from a key that may
  (`ApiKey.mints_creator_keys?/1`). The new key is
  `%{"kind" => "api", "agents" => "created"}`, nothing more.
  """
  def mint_creator_key(%ApiKey{} = minter, name, caps \\ %{}) do
    limits = ApiKey.minting_limits(minter)

    cond do
      not ApiKey.mints_creator_keys?(minter) ->
        {:error, :forbidden}

      length(list_minted_keys(minter)) >= limits.max_keys ->
        {:error, :too_many_keys}

      true ->
        with {:ok, caps} <- capped(caps, limits) do
          %ApiKey{minted_by_key_id: minter.id}
          |> ApiKey.changeset(%{
            "account_id" => minter.account_id,
            "name" => name,
            "scope" => %{"kind" => "api", "agents" => "created"}
          })
          |> ApiKey.caps_changeset(caps)
          |> Repo.insert()
        end
    end
  end

  @doc """
  Set the spend caps of a creator key `minter` made (`hourly_usd`,
  `daily_usd`; nil removes one). Never past the minter's
  `minted_daily_cap_usd`.
  """
  def set_minted_key_caps(%ApiKey{} = minter, %ApiKey{} = key, caps) do
    with {:ok, caps} <- capped(caps, ApiKey.minting_limits(minter)) do
      key |> ApiKey.caps_changeset(caps) |> Repo.update()
    end
  end

  # `%{"hourly_usd", "daily_usd"}` as the key's fields, the daily one held
  # to the minter's ceiling and defaulting to it.
  defp capped(caps, %{daily_cap_usd: ceiling}) do
    caps = Map.new(caps || %{}, fn {k, v} -> {to_string(k), v} end)
    daily = Map.get(caps, "daily_usd", ceiling)

    cond do
      ceiling && not (is_number(daily) and daily <= ceiling) -> {:error, :over_ceiling}
      true -> {:ok, %{hourly_cap_usd: caps["hourly_usd"], daily_cap_usd: daily}}
    end
  end

  @doc "The creator keys `minter` made, by id."
  def list_minted_keys(%ApiKey{id: id}) do
    Repo.all(from k in ApiKey, where: k.minted_by_key_id == ^id, order_by: k.id)
  end

  @doc "A creator key `minter` made, by name, or nil."
  def get_minted_key(%ApiKey{id: id, account_id: account_id}, name) when is_binary(name) do
    Repo.get_by(ApiKey, account_id: account_id, name: name, minted_by_key_id: id)
  end

  @doc "Revoke every key scoped to a gard. Part of destroying the gard: a key for a gard that no longer exists is a key for nothing."
  def revoke_gard_keys(account_id, gard_id) do
    keys =
      Repo.all(
        from k in ApiKey,
          where: k.account_id == ^account_id and fragment("(?->>'gard_id')::bigint = ?", k.scope, ^gard_id)
      )

    Enum.each(keys, fn key ->
      Repo.delete(key)
      broadcast_revoked(key)
    end)

    :ok
  end

  @doc "The PubSub topic a connection authenticated with `key` listens on for its revocation."
  def api_key_topic(%ApiKey{id: id}), do: "api_key:#{id}"

  defp broadcast_revoked(key) do
    Phoenix.PubSub.broadcast(Norns.PubSub, api_key_topic(key), {:api_key_revoked, key.id})
  end
end
