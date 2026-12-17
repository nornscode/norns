defmodule Norns.Credentials.GitHubApp do
  @moduledoc """
  A GitHub App credential (`kind: "github_app"`): Norns keeps the App's
  private key and mints a short installation token for each gateway request,
  restricted to the repositories that request is about.

  Which repositories a tool may reach is the subagent's definition, never the
  model's: the tool's pack settings (`settings.repos`, `owner/name`), carried
  in the stand-in. The gateway reads the request's repositories from its path
  (`/repos/<owner>/<name>/...`) or, for `/search/...`, from the `repo:`
  qualifiers in `q`. Every one must be in scope, and the token GitHub issues
  covers only them, so a request can't reach anything else the App is
  installed on. With no repositories in settings, every request is refused.

  Tokens are cached per credential and repository set until five minutes
  before they expire (GitHub issues them for an hour).
  """

  use GenServer

  @table __MODULE__
  @api "https://api.github.com"
  @slack_seconds 300
  @repo ~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/

  # ------------------------------------------------------------- the cache

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc "Forget every cached token (a rotated or deleted key, and tests)."
  def clear_cache do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  # ------------------------------------------------------------ the scope

  @doc "The repositories in a pack's settings, lowercased: `settings.repos`."
  def scope(settings) when is_map(settings) do
    settings
    |> Map.get("repos", [])
    |> List.wrap()
    |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.trim("/") |> String.downcase()))
    |> Enum.filter(&Regex.match?(@repo, &1))
    |> Enum.uniq()
  end

  def scope(_), do: []

  @doc "Whether `pem` holds an RSA private key."
  def valid_key?(pem) when is_binary(pem) do
    match?({:ok, _}, private_key(pem))
  end

  def valid_key?(_), do: false

  @doc """
  The repositories a request to api.github.com is about: the one in a
  `repos/<owner>/<name>/...` path, or the `repo:` qualifiers of a
  `search/...` query. Empty when there is none.
  """
  def request_repos(path, query) do
    case String.split(String.trim(path, "/"), "/") do
      ["repos", owner, name | _] ->
        [String.downcase(owner <> "/" <> name)]

      ["search" | _] ->
        q = URI.decode_query(query || "") |> Map.get("q", "")

        ~r/(?:^|\s)repo:("?)([^\s"]+)\1/
        |> Regex.scan(q)
        |> Enum.map(fn [_, _, repo] -> String.downcase(String.trim(repo, "/")) end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  # ------------------------------------------------------------ the token

  @doc """
  An installation token for the request, or `{:error, reason}`: no scope,
  no repository in the request, one outside the scope, the App not
  installed there, or GitHub refusing.
  """
  def token(credential_id, app_id, pem, scope, path, query) do
    repos = request_repos(path, query)

    cond do
      scope == [] -> {:error, :no_repo_scope}
      repos == [] -> {:error, :no_repo_in_request}
      Enum.any?(repos, &(&1 not in scope)) -> {:error, :repo_not_in_scope}
      true -> cached(credential_id, app_id, pem, Enum.sort(repos))
    end
  end

  defp cached(credential_id, app_id, pem, repos) do
    key = {credential_id, app_id, repos}
    now = System.system_time(:second)

    case lookup(key) do
      {token, expires} when expires - @slack_seconds > now ->
        {:ok, token}

      _ ->
        with {:ok, token, expires} <- mint(app_id, pem, repos) do
          if :ets.whereis(@table) != :undefined, do: :ets.insert(@table, {key, {token, expires}})
          {:ok, token}
        end
    end
  end

  defp lookup(key) do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, key) do
        [{^key, value}] -> value
        _ -> nil
      end
    end
  end

  # One installation holds them all (an App is installed per owner), so
  # the first repository finds it.
  defp mint(app_id, pem, [first | _] = repos) do
    with {:ok, jwt} <- jwt(app_id, pem),
         {:ok, installation} <- installation(jwt, first) do
      names = Enum.map(repos, &(&1 |> String.split("/") |> List.last()))

      case request(:post, "/app/installations/#{installation}/access_tokens", jwt, json: %{"repositories" => names}) do
        {:ok, %{status: 201, body: %{"token" => token} = body}} ->
          {:ok, token, expires_at(body["expires_at"])}

        {:ok, %{status: status}} when status in [403, 404, 422] ->
          {:error, :not_installed}

        _ ->
          {:error, :github_app_failed}
      end
    end
  end

  defp installation(jwt, repo) do
    case request(:get, "/repos/#{repo}/installation", jwt) do
      {:ok, %{status: 200, body: %{"id" => id}}} -> {:ok, id}
      {:ok, %{status: 404}} -> {:error, :not_installed}
      _ -> {:error, :github_app_failed}
    end
  end

  defp request(method, path, jwt, opts \\ []) do
    [
      method: method,
      url: @api <> path,
      headers: [
        {"authorization", "Bearer " <> jwt},
        {"accept", "application/vnd.github+json"},
        {"x-github-api-version", "2022-11-28"},
        {"user-agent", "norns-gateway"}
      ],
      retry: false,
      receive_timeout: 15_000
    ]
    |> Keyword.merge(opts)
    |> Keyword.merge(Application.get_env(:norns, :github_app_req_options, []))
    |> Req.request()
  end

  defp expires_at(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> DateTime.to_unix(at)
      _ -> System.system_time(:second) + 3000
    end
  end

  defp expires_at(_), do: System.system_time(:second) + 3000

  # ------------------------------------------------------------- the JWT

  @doc false
  def jwt(app_id, pem) do
    with {:ok, key} <- private_key(pem) do
      now = System.system_time(:second)
      header = encode(%{"alg" => "RS256", "typ" => "JWT"})
      # Backdated a minute for clock drift; GitHub allows ten minutes at most.
      payload = encode(%{"iat" => now - 60, "exp" => now + 540, "iss" => to_string(app_id)})
      signing_input = header <> "." <> payload
      signature = :public_key.sign(signing_input, :sha256, key) |> Base.url_encode64(padding: false)
      {:ok, signing_input <> "." <> signature}
    end
  end

  defp encode(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp private_key(pem) do
    case :public_key.pem_decode(pem) do
      [entry | _] ->
        case :public_key.pem_entry_decode(entry) do
          {:RSAPrivateKey, _, _, _, _, _, _, _, _, _, _} = key -> {:ok, key}
          {:PrivateKeyInfo, _, _, _, _} = info -> rsa_from_pkcs8(info)
          _ -> {:error, :not_a_private_key}
        end

      [] ->
        {:error, :not_a_private_key}
    end
  rescue
    _ -> {:error, :not_a_private_key}
  end

  # PKCS#8 ("BEGIN PRIVATE KEY"): OTP decodes it to the RSA key directly on
  # recent versions; this covers the older shape.
  defp rsa_from_pkcs8({:PrivateKeyInfo, _, _, der, _}) when is_binary(der),
    do: {:ok, :public_key.der_decode(:RSAPrivateKey, der)}

  defp rsa_from_pkcs8(_), do: {:error, :not_a_private_key}
end
