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
  printed, and the plans reconciling them would follow. Read-only.

  Only on the running node, where the subagent processes are, because
  which run a live process holds decides what to keep:

      bin/norns remote
      iex> plans = Norns.Release.audit_active_runs()

  (`fly ssh console -C "/app/bin/norns remote"` on Fly). It never starts
  the application: `bin/norns eval` would boot a second copy of it, which
  resumes the live node's runs and sees none of its processes. Anywhere but
  a running node it refuses with `{:error, :not_running_node}`.
  """
  def audit_active_runs(opts \\ []) do
    with :ok <- on_running_node(opts) do
      plans = Norns.Runs.ActiveRuns.audit()
      IO.puts("#{length(plans)} conversation(s) with more than one active run")

      for plan <- plans do
        runs =
          Enum.map_join(plan.runs, ", ", fn r ->
            "#{r.id} #{r.status}#{if r.live?, do: " (live)"}#{if r.logged_end, do: " (log ended: #{r.logged_end})"}"
          end)

        IO.puts("  conversation #{plan.conversation_id}: #{runs}; align #{inspect(plan.align)}, keep #{inspect(plan.keep)}, end #{inspect(plan.end)}")
      end

      plans
    end
  end

  @doc """
  End all but one unfinished run per conversation, as the plans an operator
  reviewed say. A dry run unless called with `apply: true` and those plans,
  in the same `bin/norns remote` session as `audit_active_runs/0`:

      iex> plans = Norns.Release.audit_active_runs()
      iex> Norns.Release.reconcile_active_runs(apply: true, plans: plans)

  Refuses with `{:error, :not_running_node}` anywhere but a running node.
  """
  def reconcile_active_runs(opts \\ []) do
    with :ok <- on_running_node(opts) do
      case Norns.Runs.ActiveRuns.reconcile(Keyword.drop(opts, [:node_check])) do
        {:ok, report} ->
          IO.puts(inspect(report, pretty: true))
          {:ok, report}

        {:error, :plans_required} = error ->
          IO.puts("Pass the plans you reviewed: reconcile_active_runs(apply: true, plans: plans)")
          error

        {:error, {:invalid_apply, value}} = error ->
          IO.puts("apply: must be true or false, not #{inspect(value)}; nothing was changed")
          error
      end
    end
  end

  # The node serving the runtime: the application is up here, with its
  # subagent supervisor and recovery watcher. `:node_check` replaces the
  # check, for tests.
  defp on_running_node(opts) do
    check = Keyword.get(opts, :node_check, &running_node?/0)

    if check.() do
      :ok
    else
      IO.puts("Run this on the running node (bin/norns remote), not with bin/norns eval.")
      {:error, :not_running_node}
    end
  end

  defp running_node? do
    List.keymember?(Application.started_applications(), @app, 0) and
      is_pid(Process.whereis(Norns.SubagentSupervisor)) and
      is_pid(Process.whereis(Norns.Subagents.Recovery))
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
