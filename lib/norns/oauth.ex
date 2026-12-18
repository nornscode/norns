defmodule Norns.OAuth do
  @moduledoc """
  Personal sign-ins: each person signs their own account (Gmail, Calendar,
  GitHub) in from a conversation, and a tool that needs it gets that
  person's token when a run acts for them. See `docs/user-oauth.md`.

    * `Norns.OAuth.Provider` — an OAuth app the Account registers.
    * `Norns.OAuth.Grant` — one person's tokens for one app on one Agent,
      keyed by the run's verified principal (`Norns.Runs.Caller`).
    * `sign_in_link/5` → `/s/:code` → the provider →
      `/oauth/callback` (`complete/2`).
    * `token_for/4` — the access token for a person, refreshed when close to
      expiry. The refresh token never leaves here. The credential gateway
      (`Norns.Credentials`) calls it for a credential with an
      `oauth_provider`, so tools only ever see stand-ins.

  Core makes these HTTP calls itself (code exchange, refresh, userinfo):
  the refresh token is what must not reach a worker, so the one party that
  holds it does the refreshing.
  """

  import Ecto.Query
  require Logger

  alias Norns.Repo
  alias Norns.Connections.Vault
  alias Norns.OAuth.{Grant, Link, Presets, Provider}
  alias Norns.Runs.Caller

  @link_max_age 15 * 60
  @refresh_margin_s 60

  # ------------------------------------------------------------ providers

  def list_providers(account_id, agents \\ :all) do
    from(p in Provider, where: p.account_id == ^account_id, order_by: p.name)
    |> scope(agents)
    |> Repo.all()
  end

  def get_provider(account_id, ref, agents \\ :all) do
    query = from(p in Provider, where: p.account_id == ^account_id) |> scope(agents)

    case Integer.parse(to_string(ref)) do
      {id, ""} -> Repo.one(where(query, [p], p.id == ^id))
      _ -> Repo.one(where(query, [p], p.name == ^to_string(ref)))
    end
  end

  # An app open to every Agent is seen only by an all-agent scope.
  defp scope(query, :all), do: query
  defp scope(query, ids) when is_list(ids), do: where(query, [p], p.agent_id in ^ids)

  @doc "The app named `name` that `agent_id` may use: its own, else the Account's."
  def provider_for(account_id, agent_id, name) do
    from(p in Provider,
      where: p.account_id == ^account_id and p.name == ^name,
      where: is_nil(p.agent_id) or p.agent_id == ^agent_id
    )
    |> Repo.one()
  end

  @doc "Register an app. `client_secret` is encrypted; it is never read back."
  def create_provider(attrs, client_secret \\ nil) do
    %Provider{}
    |> Provider.changeset(attrs)
    |> put_secret(client_secret)
    |> Repo.insert()
  end

  def update_provider(%Provider{} = provider, attrs, client_secret \\ nil) do
    provider
    |> Provider.changeset(Map.drop(attrs, ["account_id", :account_id]))
    |> put_secret(client_secret)
    |> Repo.update()
  end

  def delete_provider(%Provider{} = provider), do: Repo.delete(provider)

  defp put_secret(changeset, secret) when is_binary(secret) and secret != "",
    do:
      Ecto.Changeset.put_change(
        changeset,
        :client_secret,
        Vault.encrypt(%{"client_secret" => secret})
      )

  defp put_secret(changeset, _), do: changeset

  defp client_secret(%Provider{client_secret: blob}) do
    case Vault.decrypt(blob) do
      {:ok, %{"client_secret" => secret}} -> secret
      _ -> nil
    end
  end

  # ------------------------------------------------------------ grants

  def list_grants(account_id, agents \\ :all) do
    from(g in Grant,
      where: g.account_id == ^account_id,
      order_by: [asc: g.person_id, asc: g.id],
      preload: [:provider, :agent]
    )
    |> then(fn q ->
      case agents do
        :all -> q
        ids -> where(q, [g], g.agent_id in ^ids)
      end
    end)
    |> Repo.all()
  end

  def get_grant(account_id, id, agents \\ :all) do
    list_grants(account_id, agents) |> Enum.find(&(to_string(&1.id) == to_string(id)))
  end

  @doc "Forget a grant: its tokens are deleted. The person signs in again to use it."
  def revoke_grant(%Grant{} = grant), do: Repo.delete(grant)

  @doc """
  Who a run's tool calls act as, for personal sign-ins: the run's principal
  when it is a person; for a run with no person behind it, the first
  `person:` owner of the subagent. Nil when neither.
  """
  @spec person_for(map() | nil, [String.t()]) :: %{required(String.t()) => String.t()} | nil
  def person_for(caller, owners \\ []) do
    case Caller.principal(caller) do
      %{"kind" => "person", "id" => id} = p ->
        %{"id" => id, "name" => p["name"]}

      _ ->
        Enum.find_value(owners || [], fn
          "person:" <> id -> %{"id" => id, "name" => nil, "owner" => true}
          _ -> nil
        end)
    end
  end

  @doc """
  The access token `person_id` granted for app `provider_name` on
  `agent_id`, refreshed first when it expires within a minute. `identity`
  picks one of the person's accounts there (an email, any case); nil means
  their default, the oldest one still working.

  `{:error, :no_provider}` when no such app is registered for the Agent,
  `:not_connected` (with a sign-in link) when the person has not signed in, `:no_such_account`
  when they have but not as `identity`, `:sign_in_expired` (with a sign-in link) when a refresh failed
  (they must sign in again).
  """
  @spec token_for(integer(), integer(), String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, atom()} | {:error, :not_connected | :sign_in_expired, String.t()}
  def token_for(account_id, agent_id, provider_name, person_id, identity \\ nil) do
    case credential_for(account_id, agent_id, provider_name, person_id, identity) do
      {:ok, %{"access_token" => token}} ->
        {:ok, token}

      # With a link to sign in, which the gateway hands back to the tool.
      {:error, :not_connected} ->
        provider = provider_for(account_id, agent_id, provider_name)

        {:error, :not_connected,
         sign_in_link(account_id, agent_id, provider, %{"id" => person_id})}

      # A sign-in that stopped working (refresh refused, token revoked):
      # the same link, so the person can sign in again and the run go on.
      {:error, :expired} ->
        provider = provider_for(account_id, agent_id, provider_name)

        {:error, :sign_in_expired,
         sign_in_link(account_id, agent_id, provider, %{"id" => person_id})}

      error ->
        error
    end
  end

  @doc "Whether the person has a working sign-in for `provider` on the Agent. No refresh, no HTTP."
  def connected?(agent_id, %Provider{id: provider_id}, person_id) do
    Enum.any?(grants_for(agent_id, provider_id, person_id), &(&1.status == "active"))
  end

  @doc """
  The accounts `person_id` has signed in at app `provider_name` on
  `agent_id`, oldest (the default) first:
  `[%{"identity", "status", "default", "scopes", "last_used_at"}]`.
  """
  def accounts(account_id, agent_id, provider_name, person_id) do
    case provider_for(account_id, agent_id, provider_name) do
      nil ->
        {:error, :no_provider}

      provider ->
        grants = grants_for(agent_id, provider.id, person_id)
        default = default_grant(grants)

        {:ok,
         Enum.map(grants, fn g ->
           %{
             "identity" => g.identity,
             "status" => g.status,
             "default" => default != nil and g.id == default.id,
             "scopes" => g.scopes || [],
             "last_used_at" => g.last_used_at && DateTime.to_iso8601(g.last_used_at)
           }
         end)}
    end
  end

  @doc """
  As `token_for/5`, with what a tool may want beside the token:
  `%{"access_token", "expires_at", "identity", "scopes"}`.
  """
  def credential_for(account_id, agent_id, provider_name, person_id, identity \\ nil) do
    with %Provider{} = provider <-
           provider_for(account_id, agent_id, provider_name) || {:error, :no_provider},
         %Grant{} = grant <- pick_grant(agent_id, provider.id, person_id, identity),
         {:ok, grant, tokens} <- fresh(provider, grant) do
      {:ok, _} = grant |> Grant.changeset(%{last_used_at: now()}) |> Repo.update()

      {:ok,
       %{
         "access_token" => tokens["access_token"],
         "expires_at" => grant.expires_at && DateTime.to_iso8601(grant.expires_at),
         "identity" => grant.identity,
         "scopes" => grant.scopes
       }}
    end
  end

  defp pick_grant(agent_id, provider_id, person_id, identity) do
    grants = grants_for(agent_id, provider_id, person_id)

    cond do
      grants == [] -> {:error, :not_connected}
      blank?(identity) -> default_grant(grants)
      grant = find_identity(grants, identity) -> grant
      true -> {:error, :no_such_account}
    end
  end

  # The oldest working sign-in; else the oldest, whose refresh then reports it expired.
  defp default_grant([]), do: nil
  defp default_grant(grants), do: Enum.find(grants, &(&1.status == "active")) || hd(grants)

  defp find_identity(grants, identity) do
    wanted = identity |> String.trim() |> String.downcase()
    Enum.find(grants, &(&1.identity && String.downcase(&1.identity) == wanted))
  end

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""

  defp grants_for(nil, _provider_id, _person_id), do: []

  defp grants_for(agent_id, provider_id, person_id) do
    from(g in Grant,
      where: g.agent_id == ^agent_id and g.provider_id == ^provider_id and g.person_id == ^person_id,
      order_by: [asc: g.id]
    )
    |> Repo.all()
  end

  defp fresh(_provider, %Grant{status: "active"} = grant) when is_nil(grant.expires_at),
    do: with_tokens(grant)

  defp fresh(provider, %Grant{status: "active"} = grant) do
    if DateTime.diff(grant.expires_at, now()) > @refresh_margin_s,
      do: with_tokens(grant),
      else: refresh(provider, grant)
  end

  defp fresh(_provider, %Grant{}), do: {:error, :expired}

  defp with_tokens(grant) do
    case Vault.decrypt(grant.tokens) do
      {:ok, %{"access_token" => _} = tokens} -> {:ok, grant, tokens}
      _ -> {:error, :expired}
    end
  end

  # Under a row lock, so two tool calls at once refresh once: the second
  # finds the first's new token.
  defp refresh(provider, grant) do
    Repo.transaction(fn ->
      grant = Repo.one!(from(g in Grant, where: g.id == ^grant.id, lock: "FOR UPDATE"))

      with {:ok, old} <- Vault.decrypt(grant.tokens) do
        cond do
          grant.expires_at && DateTime.diff(grant.expires_at, now()) > @refresh_margin_s ->
            {grant, old}

          is_nil(old["refresh_token"]) ->
            mark_expired(grant, "no refresh token; sign in again")

          true ->
            case token_request(provider, %{
                   "grant_type" => "refresh_token",
                   "refresh_token" => old["refresh_token"]
                 }) do
              {:ok, body} ->
                tokens = Map.merge(old, Map.take(body, ["access_token", "refresh_token"]))

                {:ok, grant} =
                  grant |> Grant.changeset(token_attrs(tokens, body)) |> Repo.update()

                {grant, tokens}

              {:error, reason} ->
                mark_expired(grant, "refresh failed: #{reason}")
            end
        end
      else
        _ -> mark_expired(grant, "tokens unreadable; sign in again")
      end
    end)
    |> case do
      {:ok, {grant, tokens}} ->
        {:ok, grant, tokens}

      # Marked outside the transaction, which the failure rolled back.
      {:error, {:expired, detail}} ->
        grant |> Grant.changeset(%{status: "error", status_detail: detail}) |> Repo.update!()
        {:error, :expired}
    end
  end

  defp mark_expired(_grant, detail), do: Repo.rollback({:expired, detail})

  # ------------------------------------------------------------ sign-in

  @doc """
  A short link the person opens to sign `provider` in for `agent_id`
  (`<base>/s/<code>`). Stored, valid for 15 minutes, used once, bound to
  the person and, when given, the run parked waiting for it.
  """
  def sign_in_link(
        account_id,
        agent_id,
        %Provider{} = provider,
        %{"id" => person_id} = person,
        run_id \\ nil
      ) do
    code = Link.new_code()
    now = DateTime.utc_now()

    # Expired links are never read again.
    from(l in Link, where: l.expires_at < ^DateTime.add(now, -3600)) |> Repo.delete_all()

    Repo.insert!(%Link{
      account_id: account_id,
      agent_id: agent_id,
      provider_id: provider.id,
      code_hash: Link.hash(code),
      person_id: person_id,
      person_name: person["name"],
      run_id: run_id,
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
      expires_at: DateTime.add(now, @link_max_age)
    })

    base_url() <> "/s/" <> code
  end

  @doc """
  What a sign-in link is for: `{:ok, link, provider, agent}` or
  `{:error, :invalid | :expired | :used}`. Reading it does not use it up
  (chat apps fetch links to preview them); `claim_link/1` does.
  """
  def verify_link(code) when is_binary(code) do
    with %Link{} = row <- Repo.get_by(Link, code_hash: Link.hash(code)) || {:error, :invalid},
         :ok <- usable(row),
         %Provider{} = provider <-
           Repo.get_by(Provider, id: row.provider_id, account_id: row.account_id) || {:error, :invalid},
         %{} = agent <- Norns.Agents.get_agent(row.account_id, row.agent_id) || {:error, :invalid} do
      {:ok, link_claims(row), provider, agent}
    end
  end

  def verify_link(_code), do: {:error, :invalid}

  @doc "Like `verify_link/1`, and marks the link used, so a second visit is refused."
  def claim_link(code) do
    with {:ok, link, provider, agent} <- verify_link(code) do
      now = DateTime.utc_now()

      {count, _} =
        from(l in Link,
          where: l.code_hash == ^Link.hash(code) and is_nil(l.used_at) and l.expires_at > ^now
        )
        |> Repo.update_all(set: [used_at: now])

      if count == 1, do: {:ok, link, provider, agent}, else: {:error, :used}
    end
  end

  defp usable(%Link{used_at: %DateTime{}}), do: {:error, :used}

  defp usable(%Link{expires_at: expires_at}) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt, do: :ok, else: {:error, :expired}
  end

  # The claims the sign-in carries on through the provider, in the shape the
  # signed token had, so `authorize_url/2` and `complete/2` are unchanged.
  defp link_claims(%Link{} = row) do
    %{
      "a" => row.account_id,
      "g" => row.agent_id,
      "p" => row.provider_id,
      "i" => row.person_id,
      "n" => row.person_name,
      "r" => row.run_id,
      "x" => row.nonce
    }
  end

  @doc "Where to send the browser for a verified link: the provider's consent page."
  def authorize_url(link, %Provider{} = provider) do
    state = Phoenix.Token.sign(endpoint(), "oauth state", link)

    query =
      %{
        "response_type" => "code",
        "client_id" => provider.client_id,
        "redirect_uri" => redirect_uri(),
        "scope" => Enum.join(provider.scopes || [], " "),
        "state" => state,
        "code_challenge" => pkce_challenge(link["x"]),
        "code_challenge_method" => "S256"
      }
      |> Map.merge(provider.auth_params || %{})
      |> Presets.auth_params(provider)

    provider.authorize_url <> sep(provider.authorize_url) <> URI.encode_query(query)
  end

  defp sep(url), do: if(String.contains?(url, "?"), do: "&", else: "?")

  @doc """
  Finish a sign-in from the provider's redirect: exchange the code, read who
  signed in, keep the tokens. Returns the grant and the link it came from.
  """
  def complete(state, code) when is_binary(state) and is_binary(code) do
    with {:ok, link} <-
           Phoenix.Token.verify(endpoint(), "oauth state", state, max_age: @link_max_age),
         %Provider{} = provider <-
           Repo.get_by(Provider, id: link["p"], account_id: link["a"]) || {:error, :invalid},
         {:ok, body} <-
           token_request(provider, %{
             "grant_type" => "authorization_code",
             "code" => code,
             "redirect_uri" => redirect_uri(),
             "code_verifier" => pkce_verifier(link["x"])
           }),
         tokens = Map.take(body, ["access_token", "refresh_token"]),
         {:ok, grant} <- upsert_grant(link, provider, tokens, body) do
      {:ok, Repo.preload(grant, [:provider, :agent]), link}
    end
  end

  def complete(_state, _code), do: {:error, :invalid}

  defp upsert_grant(link, provider, tokens, body) do
    attrs =
      %{
        account_id: link["a"],
        agent_id: link["g"],
        provider_id: provider.id,
        person_id: link["i"],
        person_name: link["n"],
        identity: identity(provider, tokens["access_token"]),
        status: "active",
        status_detail: nil
      }
      |> Map.merge(token_attrs(tokens, body))

    # The same account signing in again refreshes its grant; another
    # account at the same provider is added beside it.
    grants = grants_for(link["g"], provider.id, link["i"])

    existing =
      case attrs.identity do
        nil -> Enum.find(grants, &is_nil(&1.identity))
        identity -> find_identity(grants, identity)
      end

    case existing do
      nil -> %Grant{} |> Grant.changeset(attrs) |> Repo.insert()
      grant -> grant |> Grant.changeset(attrs) |> Repo.update()
    end
  end

  defp token_attrs(tokens, body) do
    %{
      tokens: Vault.encrypt(tokens),
      expires_at:
        case body["expires_in"] do
          n when is_integer(n) -> DateTime.add(now(), n, :second)
          n when is_binary(n) -> DateTime.add(now(), String.to_integer(n), :second)
          _ -> nil
        end
    }
    |> then(fn attrs ->
      case body["scope"] do
        scope when is_binary(scope) ->
          Map.put(attrs, :scopes, String.split(scope, ~r/[\s,]+/, trim: true))

        _ ->
          attrs
      end
    end)
  end

  @doc "A short line on why a credential is missing, for the model and the person."
  def explain(:no_provider, name), do: "No #{name} sign-in is set up for this agent."

  def explain(:needs_person, name),
    do:
      "This tool uses the #{name} account of the person the run acts for, and this run isn't acting for a person."

  def explain(_, name), do: "#{name} isn't connected."

  def label(%Provider{} = provider), do: Presets.label(provider)

  # ------------------------------------------------------------ HTTP

  defp token_request(provider, params) do
    form =
      Map.merge(params, %{
        "client_id" => provider.client_id,
        "client_secret" => client_secret(provider)
      })

    opts =
      [
        url: provider.token_url,
        form: Enum.reject(form, fn {_, v} -> is_nil(v) end),
        headers: [{"accept", "application/json"}],
        retry: false
      ]
      |> Keyword.merge(Application.get_env(:norns, :oauth_req_options, []))

    case Req.post(Req.new(opts)) do
      {:ok, %Req.Response{status: 200, body: %{"access_token" => _} = body}} ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        error = (is_map(body) && (body["error_description"] || body["error"])) || "HTTP #{status}"
        Logger.warning("OAuth token request to #{provider.name} failed: #{inspect(error)}")
        {:error, to_string(error)}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  # Who signed in: an email where the provider gives one, else a login or id.
  defp identity(%Provider{userinfo_url: nil}, _token), do: nil

  defp identity(%Provider{userinfo_url: url} = provider, token) do
    opts =
      [url: url, auth: {:bearer, token}, retry: false]
      |> Keyword.merge(Application.get_env(:norns, :oauth_req_options, []))

    case userinfo_request(provider, opts) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} ->
        body["email"] || body["login"] || body["preferred_username"] || body["sub"] ||
          (body["id"] && to_string(body["id"]))

      _ ->
        nil
    end
  end

  # Dropbox answers userinfo only to a POST with a JSON body.
  defp userinfo_request(%Provider{preset: "dropbox"}, opts), do: Req.post(Req.new(Keyword.put(opts, :json, %{})))
  defp userinfo_request(_provider, opts), do: Req.get(Req.new(opts))

  # PKCE: the verifier is derived from the link's nonce and the server's
  # secret, so it is never in the browser and needs no storage.
  defp pkce_verifier(nonce) do
    base = Application.fetch_env!(:norns, NornsWeb.Endpoint)[:secret_key_base]
    Base.url_encode64(:crypto.mac(:hmac, :sha256, base, "oauth pkce " <> nonce), padding: false)
  end

  defp pkce_challenge(nonce),
    do: Base.url_encode64(:crypto.hash(:sha256, pkce_verifier(nonce)), padding: false)

  @doc "The URL people's browsers reach Norns on: `config :norns, :public_url`, `NORNS_PUBLIC_URL`, or the endpoint's."
  def base_url do
    (Application.get_env(:norns, :public_url) || System.get_env("NORNS_PUBLIC_URL") ||
       NornsWeb.Endpoint.url())
    |> String.trim_trailing("/")
  end

  def redirect_uri, do: base_url() <> "/oauth/callback"

  defp endpoint, do: NornsWeb.Endpoint
  defp now, do: DateTime.utc_now()
end
