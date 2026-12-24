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

  @doc """
  The conversations with more than one active run (`Norns.Runs.ActiveRuns`),
  printed, and what reconciling would do. Read-only.

      bin/norns eval 'Norns.Release.audit_active_runs()'
  """
  def audit_active_runs do
    {:ok, _} = Application.ensure_all_started(@app)
    plans = Norns.Runs.ActiveRuns.audit()
    IO.puts("#{length(plans)} conversation(s) with more than one active run")

    for plan <- plans do
      runs = Enum.map_join(plan.runs, ", ", &"#{&1.id} #{&1.status}#{if &1.live?, do: " (live)"}")
      IO.puts("  conversation #{plan.conversation_id}: #{runs}; keep #{plan.keep}, end #{inspect(plan.end)}")
    end

    plans
  end

  @doc """
  End all but one active run per conversation, as plans an operator
  reviewed say. A dry run unless called with `apply: true` and those plans:

      plans = Norns.Release.audit_active_runs()
      Norns.Release.reconcile_active_runs(apply: true, plans: plans)
  """
  def reconcile_active_runs(opts \\ []) do
    {:ok, _} = Application.ensure_all_started(@app)
    case Norns.Runs.ActiveRuns.reconcile(opts) do
      {:ok, report} ->
        IO.puts(inspect(report, pretty: true))
        {:ok, report}

      {:error, :plans_required} = error ->
        IO.puts("Pass the plans you reviewed: reconcile_active_runs(apply: true, plans: audit_active_runs())")
        error
    end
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
