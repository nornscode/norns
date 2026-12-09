defmodule Norns.Tenants.Merge do
  @moduledoc """
  Merge several tenants into one new tenant, each source becoming a realm.

      Merge.run("Deeptree", [{"anson-mackeracher-2370", "mimir"}, {"fulla", "fulla"}], dry_run: true)

  For each source tenant:

    * its `default` realm is renamed to the given realm slug (and name), and
      any other realm it has is kept as `<realm>-<old slug>`. Realm ids do
      not change, so gards, serverless workers and realm-scoped keys that
      name them keep pointing at the same realm;
    * every row of every table with a foreign key to `tenants` (core's and
      any embedding app's, found in the database's catalog) moves to the
      new tenant;
    * its API keys keep their tokens. A key over all realms is narrowed to
      the source's realms, so it sees exactly what it saw before and a
      create that names no realm still lands in the right one. Key names
      get the realm slug as a prefix (`norns` -> `mimir-norns`), since names
      are unique per tenant. Legacy keys in `tenants.api_keys` move into
      the keys table the same way;
    * a run webhook with no realm (it heard every realm of the source) is
      pinned to the source's renamed default realm; a gard or serverless
      worker with no realm list (every realm) gets the source's realms;
    * the source tenant row is deleted once nothing references it.

  The new tenant gets its own empty `default` realm and one new api key over
  all realms (the only key that can use the dashboard and the tenant-wide
  admin routes afterwards).

  Everything runs in one transaction. A dry run does all of it, reports, and
  rolls back, so it fails exactly where the real run would. Agent, trigger,
  hook and serverless worker names that collide across sources stop the
  merge before anything is written.

  Running agent processes and worker connections hold the old tenant id in
  memory: restart the app after a real run.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Tenants

  @type source :: {String.t(), String.t()} | {String.t(), String.t(), String.t()}

  @doc """
  Merge `sources` into a new tenant named `target_name`.

  Options: `:dry_run` (default `true`), `:slug` (default from the name).

  Returns `{:ok, report}` (with `report.key`, the new admin key's token, on
  a real run) or `{:error, reason}`.
  """
  def run(target_name, sources, opts \\ []) when is_binary(target_name) and is_list(sources) do
    dry_run = Keyword.get(opts, :dry_run, true)
    target_slug = Keyword.get(opts, :slug) || slugify(target_name)
    sources = Enum.map(sources, &normalize_source/1)

    result =
      Repo.transaction(
        fn ->
          with {:ok, tenants} <- load_sources(sources, target_slug),
               :ok <- check_collisions(Enum.map(tenants, fn {t, _} -> t.id end)) do
            report = merge(target_name, target_slug, tenants)
            if dry_run, do: Repo.rollback({:dry_run, report}), else: report
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end,
        timeout: :infinity
      )

    case result do
      {:ok, report} -> {:ok, Map.put(report, :dry_run, false)}
      {:error, {:dry_run, report}} -> {:ok, report |> Map.put(:dry_run, true) |> Map.delete(:key)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in Postgrex.Error -> {:error, Exception.message(e)}
  end

  @doc "A plain-text report of `run/3`'s result, for an operator's terminal."
  def format({:ok, report}) do
    header =
      if report.dry_run,
        do: "DRY RUN: nothing was written. Pass dry_run: false to merge.",
        else: "Merged."

    sources =
      Enum.map(report.sources, fn s ->
        realms = Enum.map(s.realms, fn r -> "    realm #{r.from} -> #{r.to} (id #{r.id})" end)

        keys =
          Enum.map(s.keys, fn k ->
            "    key #{k.from} -> #{k.to} [#{k.kind}] scope #{inspect(k.scope_before)} -> #{inspect(k.scope_after)}"
          end)

        moved =
          s.moved
          |> Enum.filter(fn {_table, n} -> n > 0 end)
          |> Enum.map(fn {table, n} -> "    #{table}: #{n}" end)

        notes = Enum.map(s.notes, &"    note: #{&1}")

        [
          "  #{s.name} (#{s.slug}, id #{s.id}) -> realm #{s.realm}",
          "    agents: #{Enum.join(s.agents, ", ")}"
          | realms ++ keys ++ ["    rows moved:" | moved] ++ notes
        ]
      end)

    key_line =
      case report do
        %{key: key} when is_binary(key) -> "  new admin key \"admin\" over all realms (shown once): #{key}"
        _ -> "  new admin key \"admin\" over all realms (token printed on the real run)"
      end

    [
      header,
      "Target: #{report.target.name} (#{report.target.slug}, id #{report.target.id}) with an empty default realm",
      key_line
      | List.flatten(sources)
    ]
    |> Enum.join("\n")
  end

  def format({:error, reason}) when is_binary(reason), do: "Not merged: #{reason}"
  def format({:error, reason}), do: "Not merged: #{inspect(reason)}"

  # -- Steps --

  defp normalize_source({slug, realm}), do: normalize_source({slug, realm, String.capitalize(realm)})
  defp normalize_source({slug, realm, name}), do: %{slug: slug, realm: realm, realm_name: name}

  defp load_sources(sources, target_slug) do
    slugs = Enum.map(sources, & &1.slug)
    realms = Enum.map(sources, & &1.realm)

    tenants =
      Repo.all(from t in Tenants.Tenant, where: t.slug in ^slugs, lock: "FOR UPDATE")
      |> Map.new(&{&1.slug, &1})

    cond do
      sources == [] ->
        {:error, "no source tenants given"}

      Enum.uniq(slugs) != slugs ->
        {:error, "a source tenant is listed twice"}

      Enum.uniq(realms) != realms ->
        {:error, "two sources map to the same realm slug"}

      bad = Enum.find(realms, &(not valid_realm_slug?(&1))) ->
        {:error, "realm slug #{inspect(bad)} is not valid (lowercase letters, digits, dashes; not \"default\")"}

      missing = Enum.find(slugs, &(not Map.has_key?(tenants, &1))) ->
        {:error, "no tenant with slug #{inspect(missing)}"}

      Repo.exists?(from t in Tenants.Tenant, where: t.slug == ^target_slug) ->
        {:error, "a tenant with slug #{inspect(target_slug)} already exists"}

      true ->
        {:ok, Enum.map(sources, &{Map.fetch!(tenants, &1.slug), &1})}
    end
  end

  defp valid_realm_slug?(slug) do
    is_binary(slug) and slug != Norns.Realms.default_slug() and slug =~ ~r/^[a-z0-9][a-z0-9-]{0,62}$/
  end

  # Names that are unique per tenant and that clients may look things up by.
  # Renaming them would break a client, so a collision stops the merge.
  @unique_names [
    {"agents", "name", "archived_at IS NULL"},
    {"triggers", "name", "TRUE"},
    {"hooks", "name", "TRUE"},
    {"serverless_workers", "worker_id", "TRUE"}
  ]

  defp check_collisions(tenant_ids) do
    collisions =
      Enum.flat_map(@unique_names, fn {table, column, where} ->
        %{rows: rows} =
          Repo.query!(
            """
            SELECT #{column} FROM #{table}
            WHERE tenant_id = ANY($1) AND #{where}
            GROUP BY #{column} HAVING COUNT(DISTINCT tenant_id) > 1
            ORDER BY #{column}
            """,
            [tenant_ids]
          )

        Enum.map(rows, fn [name] -> "#{table}.#{column} #{inspect(name)}" end)
      end)

    if collisions == [],
      do: :ok,
      else: {:error, "names used in more than one source (rename one first): " <> Enum.join(collisions, ", ")}
  end

  defp merge(target_name, target_slug, tenants) do
    {:ok, target} = Tenants.create_tenant(%{name: target_name, slug: target_slug})
    tables = tenant_tables()

    source_reports = Enum.map(tenants, fn {tenant, spec} -> merge_source(tenant, spec, target, tables) end)

    key = Tenants.generate_api_key()
    {:ok, _} = Tenants.create_admin_key(target.id, "admin", token: key)

    %{target: %{id: target.id, name: target.name, slug: target.slug}, sources: source_reports, key: key}
  end

  defp merge_source(tenant, spec, target, tables) do
    agents =
      Repo.all(
        from a in "agents",
          where: a.tenant_id == ^tenant.id and is_nil(a.archived_at),
          order_by: a.name,
          select: a.name
      )

    {realm_report, realm_ids, default_id} = rename_realms(tenant, spec)
    notes = narrow_realm_less_rows(tenant, realm_ids, default_id)
    keys = rename_keys(tenant, spec, realm_ids)
    keys = keys ++ move_legacy_keys(tenant, spec, realm_ids, Enum.map(keys, & &1.to))

    moved =
      for {table, column} <- tables do
        %{num_rows: n} =
          Repo.query!("UPDATE #{quote_ident(table)} SET #{quote_ident(column)} = $1 WHERE #{quote_ident(column)} = $2", [
            target.id,
            tenant.id
          ])

        {table, n}
      end

    Repo.query!("DELETE FROM tenants WHERE id = $1", [tenant.id])

    %{
      id: tenant.id,
      name: tenant.name,
      slug: tenant.slug,
      realm: spec.realm,
      agents: agents,
      realms: realm_report,
      keys: keys,
      moved: moved,
      notes: notes
    }
  end

  defp rename_realms(tenant, spec) do
    default = Norns.Realms.default_realm!(tenant.id)
    realms = Norns.Realms.list_realms(tenant.id)

    report =
      for realm <- realms do
        {slug, name} =
          if realm.id == default.id,
            do: {spec.realm, spec.realm_name},
            else: {String.slice("#{spec.realm}-#{realm.slug}", 0, 63), realm.name}

        Repo.query!("UPDATE realms SET slug = $1, name = $2, updated_at = now() WHERE id = $3", [slug, name, realm.id])
        %{id: realm.id, from: realm.slug, to: slug}
      end

    {report, Enum.map(realms, & &1.id), default.id}
  end

  defp narrow_realm_less_rows(tenant, realm_ids, default_id) do
    %{num_rows: hooks} =
      Repo.query!("UPDATE run_webhooks SET realm_id = $1 WHERE tenant_id = $2 AND realm_id IS NULL", [
        default_id,
        tenant.id
      ])

    gard_notes =
      for table <- ~w(gards serverless_workers) do
        %{num_rows: n} =
          Repo.query!("UPDATE #{table} SET realm_ids = $1 WHERE tenant_id = $2 AND realm_ids IS NULL", [
            realm_ids,
            tenant.id
          ])

        if n > 0, do: "#{n} #{table} over all realms now serve this source's realms only"
      end

    hook_note =
      cond do
        hooks == 0 -> nil
        length(realm_ids) > 1 -> "#{hooks} run webhooks over all realms now hear only the renamed default realm"
        true -> "#{hooks} run webhooks over all realms now hear this realm only"
      end

    Enum.reject([hook_note | gard_notes], &is_nil/1)
  end

  # Keys from the legacy map become table keys over the source's realms.
  # Runs after rename_keys, so `taken` holds the names already in use.
  defp move_legacy_keys(tenant, spec, realm_ids, taken) do
    existing = Repo.all(from k in Tenants.ApiKey, select: k.token) |> MapSet.new()

    reports =
      for {name, token} <- tenant.api_keys || %{}, is_binary(token), not MapSet.member?(existing, token) do
        new_name = key_name(spec, name)
        new_name = if new_name in taken, do: key_name(spec, name <> "-legacy"), else: new_name

        Repo.insert!(%Tenants.ApiKey{
          tenant_id: tenant.id,
          name: new_name,
          token: token,
          scope: %{"kind" => "api", "realms" => realm_ids}
        })

        %{from: "#{name} (legacy)", to: new_name, kind: "api", scope_before: "all", scope_after: realm_ids}
      end

    Repo.query!("UPDATE tenants SET api_keys = '{}'::jsonb WHERE id = $1", [tenant.id])
    reports
  end

  defp rename_keys(tenant, spec, realm_ids) do
    keys =
      Repo.all(
        from k in Tenants.ApiKey,
          where: k.tenant_id == ^tenant.id,
          order_by: k.id
      )

    for key <- keys do
      scope =
        case key.scope do
          %{"kind" => "api", "realms" => "all"} = scope -> Map.put(scope, "realms", realm_ids)
          scope -> scope
        end

      new_name = key_name(spec, key.name)

      Repo.query!("UPDATE api_keys SET name = $1, scope = $2, updated_at = now() WHERE id = $3", [
        new_name,
        scope,
        key.id
      ])

      %{
        from: key.name,
        to: new_name,
        kind: key.scope["kind"],
        scope_before: scope_label(key.scope),
        scope_after: scope_label(scope)
      }
    end
  end

  defp scope_label(%{"kind" => "api", "realms" => realms}), do: realms
  defp scope_label(%{"kind" => "worker", "gard_id" => gard_id}), do: "gard #{gard_id}"
  defp scope_label(scope), do: scope

  defp key_name(spec, name), do: String.slice("#{spec.realm}-#{name}", 0, 100)

  # Every (table, column) with a foreign key to tenants(id), in this schema.
  defp tenant_tables do
    %{rows: rows} =
      Repo.query!("""
      SELECT DISTINCT kcu.table_name, kcu.column_name
      FROM information_schema.table_constraints tc
      JOIN information_schema.key_column_usage kcu
        ON kcu.constraint_name = tc.constraint_name AND kcu.table_schema = tc.table_schema
      JOIN information_schema.constraint_column_usage ccu
        ON ccu.constraint_name = tc.constraint_name AND ccu.table_schema = tc.table_schema
      WHERE tc.constraint_type = 'FOREIGN KEY'
        AND tc.table_schema = current_schema()
        AND ccu.table_name = 'tenants'
        AND ccu.column_name = 'id'
      ORDER BY 1, 2
      """)

    Enum.map(rows, fn [table, column] -> {table, column} end)
  end

  defp quote_ident(name), do: ~s("#{String.replace(name, "\"", "\"\"")}")

  defp slugify(name) do
    name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
  end
end
