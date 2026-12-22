defmodule Norns.Credentials.Credential do
  @moduledoc """
  A secret a tool may use without seeing it (`Norns.Credentials`).

  `secret` is encrypted at rest (`Norns.Connections.Vault`) and never read
  back through the API or dashboard. With `oauth_provider` set there is no
  stored secret: the gateway uses the run's caller's own token from that
  provider. `hosts` are the only hosts the secret is ever sent to.

  Only the Agents it is for may use it, whatever a definition names: its own
  Agent (`agent_id`), the Agents it is shared with (`shared_with`, ids), or
  with `every_agent` all of the Account's, later ones included.

  `person` makes it one person's own (a run caller id, e.g.
  `"builder-app:42"`): it is used only on runs acting for that person, and
  for them it comes ahead of the account's credential of the same name. So
  each user of an app can bring their own key under a name every agent
  already uses.

  `kind` is "secret" (the secret is sent as-is) or "github_app" (the secret
  is a GitHub App's private key, kept with its `app_id`; the gateway mints a
  short installation token per request, for the repositories in the tool's
  pack settings only: `Norns.Credentials.GitHubApp`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "credentials" do
    field(:name, :string)
    field(:secret, :binary, redact: true)
    field(:oauth_provider, :string)
    field(:kind, :string, default: "secret")
    field(:hosts, {:array, :string}, default: [])
    field(:last_used_at, :utc_datetime_usec)
    field(:person, :string)
    field(:shared_with, {:array, :integer}, default: [])
    field(:every_agent, :boolean, default: false)

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:agent, Norns.Agents.Agent)

    timestamps(type: :utc_datetime_usec)
  end

  @kinds ~w(secret github_app)

  @host ~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*(:\d{1,5})?\z/

  def changeset(credential, attrs) do
    credential
    |> cast(attrs, [:account_id, :agent_id, :name, :oauth_provider, :hosts, :kind, :person, :shared_with, :every_agent])
    |> update_change(:shared_with, &Enum.uniq/1)
    |> validate_person_sharing()
    |> validate_length(:person, min: 1, max: 200)
    |> validate_inclusion(:kind, @kinds)
    |> default_github_hosts()
    |> update_change(:hosts, fn hosts -> hosts |> Enum.map(&String.downcase(String.trim(&1))) |> Enum.uniq() end)
    |> validate_required([:account_id, :name])
    |> validate_format(:name, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/,
      message: "use lowercase letters, digits, - and _"
    )
    |> validate_format(:oauth_provider, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/)
    |> validate_hosts_present()
    |> validate_github_hosts()
    |> validate_change(:hosts, fn :hosts, hosts ->
      case Enum.reject(hosts, &Regex.match?(@host, &1)) do
        [] -> []
        bad -> [hosts: "not a host name: #{Enum.join(bad, ", ")}"]
      end
    end)
    |> unique_constraint([:account_id, :name], name: :credentials_account_id_name_index, message: "is already a credential in this account")
    |> unique_constraint([:account_id, :name], name: :credentials_account_id_name_person_index, error_key: :name, message: "is already one of this person's credentials")
    |> foreign_key_constraint(:agent_id)
  end

  # Any Agent could name it for a person who never chose that Agent.
  defp validate_person_sharing(changeset) do
    if get_field(changeset, :person) && get_field(changeset, :every_agent),
      do: add_error(changeset, :agents, "a person's credential is for named agents, not all"),
      else: changeset
  end

  # A GitHub App's tokens only ever go to GitHub's API.
  defp default_github_hosts(changeset) do
    if get_field(changeset, :kind) == "github_app" and get_field(changeset, :hosts) in [nil, []],
      do: put_change(changeset, :hosts, ["api.github.com"]),
      else: changeset
  end

  defp validate_github_hosts(changeset) do
    if get_field(changeset, :kind) == "github_app" and get_field(changeset, :hosts) != ["api.github.com"],
      do: add_error(changeset, :hosts, "a GitHub App credential is sent to api.github.com only"),
      else: changeset
  end

  defp validate_hosts_present(changeset) do
    case get_field(changeset, :hosts) do
      [_ | _] -> changeset
      _ -> add_error(changeset, :hosts, "name at least one host the secret may be sent to")
    end
  end

  def kind(%__MODULE__{oauth_provider: p}) when is_binary(p), do: "oauth"
  def kind(%__MODULE__{kind: "github_app"}), do: "github_app"
  def kind(%__MODULE__{}), do: "secret"
end
