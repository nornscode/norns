defmodule Norns.Release do
  @moduledoc """
  Release tasks: migrations, and creating tenants from an operator shell.

  There is no public sign-up. An operator creates a tenant with

      bin/norns eval 'Norns.Release.create_tenant("Acme")'

  (or `fly ssh console -C "/app/bin/norns eval '...'"` on Fly), which prints
  the tenant's API key once. Locally: `mix run -e 'Norns.Release.create_tenant("Acme")'`.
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

  @doc "Create a tenant with one full API key and print the key. Returns `{:ok, tenant, key}`."
  def create_tenant(name) when is_binary(name) and name != "" do
    {:ok, _} = Application.ensure_all_started(@app)

    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> case do
        "" -> "tenant"
        base -> base
      end

    key = Norns.Tenants.generate_api_key()

    # An api key over all realms, in the keys table so it can be revoked.
    with {:ok, tenant} <- Norns.Tenants.create_tenant(%{name: name, slug: slug}),
         {:ok, _} <- Norns.Tenants.create_admin_key(tenant.id, "norns", token: key) do
      IO.puts("Created tenant #{tenant.name} (#{tenant.slug}, id #{tenant.id})")
      IO.puts("API key (shown once): #{key}")
      {:ok, tenant, key}
    else
      {:error, changeset} ->
        IO.puts("Could not create tenant: #{inspect(changeset.errors)}")
        {:error, changeset}
    end
  end

  @doc """
  Merge tenants into a new one, each source becoming a realm
  (`Norns.Tenants.Merge`). A dry run by default: it does the whole merge in
  a transaction, prints what it did and rolls back. Pass `dry_run: false` to
  write it. Restart the app afterwards.

      bin/norns eval 'Norns.Release.merge_tenants("Deeptree", [{"fulla", "fulla"}, {"goodhype", "goodhype"}])'
      bin/norns eval 'Norns.Release.merge_tenants("Deeptree", [...], dry_run: false)'

  Starts only the repo, not the app, so it is safe to run next to a live
  server.
  """
  def merge_tenants(target_name, sources, opts \\ []) do
    load_app()
    [repo | _] = repos()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(repo, fn _repo -> Norns.Tenants.Merge.run(target_name, sources, opts) end)

    IO.puts(Norns.Tenants.Merge.format(result))
    result
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
