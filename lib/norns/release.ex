defmodule Norns.Release do
  @moduledoc """
  Release tasks: migrations, and creating accounts from an operator shell.

  There is no public sign-up. An operator creates an account with

      bin/norns eval 'Norns.Release.create_account("Acme")'

  (or `fly ssh console -C "/app/bin/norns eval '...'"` on Fly), which prints
  the account's API key once. Locally: `mix run -e 'Norns.Release.create_account("Acme")'`.
  """

  @app :norns

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc "Create an account with one full API key and print the key. Returns `{:ok, account, key}`."
  def create_account(name) when is_binary(name) and name != "" do
    {:ok, _} = Application.ensure_all_started(@app)

    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> case do
        "" -> "account"
        base -> base
      end

    key = Norns.Accounts.generate_api_key()

    # An api key over all agents, in the keys table so it can be revoked.
    with {:ok, account} <- Norns.Accounts.create_account(%{name: name, slug: slug}),
         {:ok, _} <- Norns.Accounts.create_admin_key(account.id, "norns", token: key) do
      IO.puts("Created tenant #{account.name} (#{account.slug}, id #{account.id})")
      IO.puts("API key (shown once): #{key}")
      {:ok, account, key}
    else
      {:error, changeset} ->
        IO.puts("Could not create tenant: #{inspect(changeset.errors)}")
        {:error, changeset}
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
