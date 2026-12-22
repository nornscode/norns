defmodule Norns.Agents.ModelKeys do
  @moduledoc """
  An Agent's own model keys: bring your own key (BYOK).

  `agents.model_keys` maps a provider to the name of a credential
  (`Norns.Credentials`) that holds the Agent's API key for it, such as
  `%{"anthropic" => "pls-anthropic-key"}`. When a subagent's model belongs
  to one of those providers, its LLM tasks carry a `model_key`:

      %{"provider" => "anthropic", "key" => "nst_...", "host" => "api.anthropic.com"}

  The key is a stand-in, as on tool tasks. The worker sends the model call
  through the gateway (`/gateway/<host>`) with the stand-in as its API key;
  the gateway swaps the real key in. A shared worker never sees the key, and
  the key goes nowhere but the provider's host.

  A worker that used it says so (`"model_key" => "agent"` on its result),
  and the call is then not the operator's to bill (`Norns.Limits`): the
  result is not marked `shared_worker`, and its event carries `own_key`.
  """

  import Ecto.Query

  alias Norns.Agents.Agent
  alias Norns.Credentials
  alias Norns.Credentials.Credential
  alias Norns.Repo

  # provider => the API host its key is sent to. The worker knows each
  # provider's base path; core knows only where the key may go.
  @providers %{
    "anthropic" => "api.anthropic.com",
    "openai" => "api.openai.com",
    "openrouter" => "openrouter.ai",
    "xai" => "api.x.ai",
    "deepseek" => "api.deepseek.com",
    "mistral" => "api.mistral.ai"
  }

  @doc "The providers an Agent can bring a key for, with each one's host."
  def providers, do: @providers

  @doc "The host a provider's key is sent to."
  def host(provider), do: Map.get(@providers, provider)

  @doc """
  The provider of a model id, or nil. A `provider/` prefix names it
  (`openrouter/anthropic/claude-sonnet-5` is OpenRouter's); a bare id is
  known by its family (`claude-*` Anthropic, `gpt-*` and `o<n>` OpenAI,
  `grok-*` xAI, `deepseek-*`, `mistral-*`).
  """
  def provider_for(model) when is_binary(model) do
    model = String.downcase(model)

    case String.split(model, "/", parts: 2) do
      [prefix, _rest] -> prefix
      [bare] -> family(bare)
    end
  end

  def provider_for(_), do: nil

  defp family("claude" <> _), do: "anthropic"
  defp family("gpt-" <> _), do: "openai"
  defp family("chatgpt" <> _), do: "openai"
  defp family("grok" <> _), do: "xai"
  defp family("deepseek" <> _), do: "deepseek"
  defp family("mistral" <> _), do: "mistral"
  defp family("codestral" <> _), do: "mistral"

  defp family(<<"o", d, _::binary>>) when d in ?1..?9, do: "openai"
  defp family(_), do: nil

  @doc """
  Set an Agent's model keys. `keys` maps providers to credential names;
  a nil or blank name removes that provider's key. Each credential must
  exist in the account, be usable by this Agent (its own, or shared
  with it), and list the provider's host.
  """
  def put(%Agent{} = agent, keys) when is_map(keys) do
    keys = Map.new(keys, fn {k, v} -> {to_string(k), blank(v)} end)

    errors =
      Enum.flat_map(keys, fn
        {provider, _} when not is_map_key(@providers, provider) ->
          ["#{provider}: not a provider (one of #{Enum.join(Enum.sort(Map.keys(@providers)), ", ")})"]

        {_provider, nil} ->
          []

        {provider, name} ->
          case check(agent, provider, name) do
            :ok -> []
            {:error, message} -> ["#{provider}: #{message}"]
          end
      end)

    if errors == [] do
      merged =
        Enum.reduce(keys, agent.model_keys || %{}, fn
          {provider, nil}, acc -> Map.delete(acc, provider)
          {provider, name}, acc -> Map.put(acc, provider, name)
        end)

      agent |> Ecto.Changeset.change(model_keys: merged) |> Repo.update()
    else
      {:error, errors}
    end
  end

  def put(%Agent{}, _keys), do: {:error, ["model_keys: a map of provider to credential name"]}

  defp blank(nil), do: nil
  defp blank(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
  defp blank(v), do: to_string(v)

  defp check(agent, provider, name) do
    host = host(provider)

    case Credentials.get_credential(agent.account_id, name) do
      nil -> {:error, "no credential named #{name}"}
      %Credential{oauth_provider: p} when is_binary(p) -> {:error, "#{name} is a personal sign-in, not a key"}
      %Credential{kind: "github_app"} -> {:error, "#{name} is a GitHub App key"}
      credential ->
        cond do
          not Credentials.usable_by?(credential, agent.id) -> {:error, "#{name} is not shared with this Agent"}
          host not in credential.hosts -> {:error, "#{name} may not be sent to #{host}; add that host to it"}
          true -> :ok
        end
    end
  end

  @doc """
  Save a pasted key as the Agent's key for `provider`: a credential named
  `<agent slug>-<provider>-key`, scoped to the Agent and sent only to the
  provider's host, created or rotated, then named in `model_keys`.
  """
  def save_key(%Agent{} = agent, provider, secret) when is_map_key(@providers, provider) do
    name = String.slice("#{agent.slug}-#{provider}", 0, 59) <> "-key"
    host = host(provider)

    result =
      case Credentials.get_credential(agent.account_id, name) do
        nil ->
          Credentials.create_credential(
            %{account_id: agent.account_id, agent_id: agent.id, name: name, hosts: [host]},
            secret
          )

        %Credential{agent_id: id} = credential when id == agent.id ->
          Credentials.update_credential(credential, %{hosts: Enum.uniq([host | credential.hosts])}, secret)

        _other ->
          {:error, "a credential named #{name} already belongs to another Agent"}
      end

    with {:ok, _credential} <- result do
      put(agent, %{provider => name})
    end
  end

  def save_key(_agent, provider, _secret), do: {:error, "#{provider} is not a provider"}

  @doc """
  The `model_key` an LLM task for `model` carries, or nil: a stand-in for
  the Agent's key for the model's provider.
  """
  def for_task(_account_id, nil, _model, _run_id), do: nil

  def for_task(account_id, agent_id, model, run_id) do
    with provider when is_binary(provider) <- provider_for(model),
         host when is_binary(host) <- host(provider),
         name when is_binary(name) <- name_for(agent_id, provider),
         %Credential{} = credential <- Credentials.get_credential(account_id, name),
         true <- Credentials.usable_by?(credential, agent_id),
         stand_in when is_binary(stand_in) <- Credentials.model_key_stand_in(credential, account_id, agent_id, run_id, provider) do
      %{"provider" => provider, "key" => stand_in, "host" => host}
    else
      _ -> nil
    end
  end

  defp name_for(agent_id, provider) do
    from(a in Agent, where: a.id == ^agent_id, select: a.model_keys)
    |> Repo.one()
    |> case do
      %{} = keys -> keys[provider]
      _ -> nil
    end
  end

  @doc "Whether the Agent has any model key of its own."
  def any?(%Agent{model_keys: keys}), do: map_size(keys || %{}) > 0
  def any?(_), do: false
end
