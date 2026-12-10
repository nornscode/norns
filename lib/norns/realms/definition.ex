defmodule Norns.Realms.Definition do
  @moduledoc """
  A realm's agents declared in one definition and pushed whole.

      %{
        "subagents" => [
          %{"name" => "fulla", "system_prompt" => "...", "model" => "...",
            "model_config" => %{...}, "max_steps" => 50, "family" => nil},
          ...
        ],
        "channels" => [%{"name" => "signal", "to" => ["fulla", "fulla-social"]}]
      }

  A push creates or updates each declared agent and archives the agents an
  earlier push declared that this one leaves out (an agent made some other
  way is never touched; one with a run under way is kept, and reported).
  When the definition differs from the realm's latest version, it is stored
  as the next version with a diff; a push that changes nothing makes no
  version. Agents record the version they were last declared in, and runs
  the version their agent was on.

  Channels are the ways in that the app runs itself (a Signal bridge, a web
  page). Schedules and webhooks stay triggers and hooks.
  """

  import Ecto.Query

  alias Norns.Agents.Agent
  alias Norns.Realms.{Realm, Version}
  alias Norns.Repo

  @fields ~w(system_prompt model purpose max_steps model_config tools_config family role)
  # A field left out takes its default, except purpose and role: those are
  # also set on the dashboard (a pinned role), and a push that doesn't name
  # them leaves them as they are.
  @defaults %{"model" => "claude-sonnet-5", "max_steps" => 50, "model_config" => %{}, "tools_config" => %{}, "family" => nil}

  @doc """
  Push `params` as the definition of `realm`. `{:ok, result}` with the
  version number, whether it changed, the diff, the live agents and any kept
  because a run was under way; or `{:error, errors}`, a map of field to
  messages, with nothing written.
  """
  def push(tenant_id, %Realm{} = realm, params) when is_map(params) do
    with {:ok, definition} <- normalize(params) do
      Repo.transaction(fn ->
        latest = latest(realm.id)
        previous = (latest && latest.definition) || %{"subagents" => [], "channels" => []}
        diff = diff(previous, definition)
        changed? = latest == nil or diff != empty_diff()

        number =
          if changed? do
            number = ((latest && latest.number) || 0) + 1

            Repo.insert!(%Version{tenant_id: tenant_id, realm_id: realm.id, number: number, definition: definition, diff: diff})

            number
          else
            latest.number
          end

        case apply_agents(tenant_id, realm, definition, number) do
          {:ok, kept} ->
            %{version: number, changed: changed?, diff: diff, kept: kept, agents: live_agents(tenant_id, realm.id)}

          {:error, errors} ->
            Repo.rollback(errors)
        end
      end)
    end
  end

  @doc "The realm's latest version, or nil."
  def latest(realm_id) do
    Repo.one(from v in Version, where: v.realm_id == ^realm_id, order_by: [desc: v.number], limit: 1)
  end

  @doc "The realm's versions, newest first."
  def list_versions(realm_id, limit \\ 50) do
    Repo.all(from v in Version, where: v.realm_id == ^realm_id, order_by: [desc: v.number], limit: ^limit)
  end

  @doc "The channels the realm's latest version declares."
  def channels(realm_id) do
    case latest(realm_id) do
      %Version{definition: %{"channels" => channels}} -> channels
      _ -> []
    end
  end

  # -- normalizing ------------------------------------------------------------

  defp normalize(params) do
    subagents = Map.get(params, "subagents")
    channels = Map.get(params, "channels", [])

    cond do
      not is_list(subagents) or subagents == [] ->
        {:error, %{subagents: ["must be a non-empty list"]}}

      not is_list(channels) ->
        {:error, %{channels: ["must be a list"]}}

      true ->
        with {:ok, subagents} <- normalize_subagents(subagents),
             {:ok, channels} <- normalize_channels(channels, MapSet.new(subagents, & &1["name"])) do
          {:ok, %{"subagents" => subagents, "channels" => channels}}
        end
    end
  end

  defp normalize_subagents(list) do
    normalized =
      Enum.map(list, fn
        %{"name" => name, "system_prompt" => prompt} = sub when is_binary(name) and name != "" and is_binary(prompt) ->
          {:ok, @defaults |> Map.merge(Map.take(sub, @fields)) |> Map.put("name", name) |> drop_nil_maps()}

        sub ->
          {:error, "every subagent needs a name and a system_prompt (#{inspect(Map.get(sub, "name"))})"}
      end)

    case for({:error, msg} <- normalized, do: msg) do
      [] ->
        subs = for {:ok, sub} <- normalized, do: sub
        names = Enum.map(subs, & &1["name"])
        dupes = Enum.uniq(names -- Enum.uniq(names))

        if dupes == [],
          do: {:ok, Enum.sort_by(subs, & &1["name"])},
          else: {:error, %{subagents: ["names appear twice: #{Enum.join(dupes, ", ")}"]}}

      messages ->
        {:error, %{subagents: messages}}
    end
  end

  defp drop_nil_maps(sub) do
    sub
    |> Map.update!("model_config", &(&1 || %{}))
    |> Map.update!("tools_config", &(&1 || %{}))
  end

  defp normalize_channels(list, names) do
    result =
      Enum.map(list, fn
        %{"name" => name} = ch when is_binary(name) and name != "" ->
          to = ch |> Map.get("to", []) |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.sort()

          case Enum.reject(to, &MapSet.member?(names, &1)) do
            [] -> {:ok, %{"name" => name, "to" => to}}
            unknown -> {:error, "channel #{name} reaches undeclared subagents: #{Enum.join(unknown, ", ")}"}
          end

        _ ->
          {:error, "every channel needs a name"}
      end)

    case for({:error, msg} <- result, do: msg) do
      [] -> {:ok, result |> Enum.map(fn {:ok, ch} -> ch end) |> Enum.sort_by(& &1["name"])}
      messages -> {:error, %{channels: messages}}
    end
  end

  # -- diff -------------------------------------------------------------------

  defp empty_diff, do: %{"added" => [], "removed" => [], "changed" => %{}, "channels_added" => [], "channels_removed" => []}

  @doc false
  def diff(previous, current) do
    before = Map.new(previous["subagents"] || [], &{&1["name"], &1})
    now = Map.new(current["subagents"], &{&1["name"], &1})

    changed =
      for {name, sub} <- now,
          Map.has_key?(before, name),
          fields <- [changed_fields(before[name], sub)],
          fields != [],
          into: %{},
          do: {name, fields}

    %{
      "added" => now |> Map.keys() |> Enum.reject(&Map.has_key?(before, &1)) |> Enum.sort(),
      "removed" => before |> Map.keys() |> Enum.reject(&Map.has_key?(now, &1)) |> Enum.sort(),
      "changed" => changed,
      "channels_added" => (current["channels"] -- (previous["channels"] || [])) |> Enum.map(& &1["name"]),
      "channels_removed" => ((previous["channels"] || []) -- current["channels"]) |> Enum.map(& &1["name"])
    }
  end

  defp changed_fields(old, new) do
    for field <- @fields, Map.get(old, field) != Map.get(new, field), do: field
  end

  @doc "A one-line account of a diff: \"reminder: system_prompt; added fulla-meeting\"."
  def summarize(%{} = diff) do
    parts =
      Enum.map(Enum.sort(diff["changed"] || %{}), fn {name, fields} -> "#{name}: #{Enum.join(fields, ", ")}" end) ++
        listed("added", diff["added"]) ++
        listed("removed", diff["removed"]) ++
        Enum.map(diff["channels_added"] || [], &"channel #{&1} added") ++
        Enum.map(diff["channels_removed"] || [], &"channel #{&1} removed")

    if parts == [], do: "first version", else: Enum.join(parts, "; ")
  end

  defp listed(_verb, names) when names in [nil, []], do: []
  defp listed(verb, names), do: ["#{verb} #{Enum.join(names, ", ")}"]

  # -- applying ---------------------------------------------------------------

  defp apply_agents(tenant_id, realm, definition, number) do
    names = Enum.map(definition["subagents"], & &1["name"])

    existing =
      Repo.all(from a in Agent, where: a.tenant_id == ^tenant_id and a.name in ^names)
      |> Map.new(&{&1.name, &1})

    elsewhere = for {name, %Agent{realm_id: r}} <- existing, r != realm.id, do: name

    if elsewhere != [] do
      {:error, %{subagents: ["already used in another realm: #{Enum.join(Enum.sort(elsewhere), ", ")}"]}}
    else
      results =
        Enum.map(definition["subagents"], fn sub ->
          attrs =
            sub
            |> Map.take(@fields)
            |> Map.merge(%{"name" => sub["name"], "definition_version" => number, "archived_at" => nil})

          case existing[sub["name"]] do
            nil ->
              %Agent{}
              |> Agent.changeset(Map.merge(attrs, %{"tenant_id" => tenant_id, "realm_id" => realm.id, "status" => "idle"}))
              |> Repo.insert()

            agent ->
              agent
              |> Agent.changeset(attrs)
              |> Repo.update()
          end
        end)

      case for({:error, cs} <- results, do: cs) do
        [] -> {:ok, archive_undeclared(tenant_id, realm.id, names)}
        [cs | _] -> {:error, Ecto.Changeset.traverse_errors(cs, fn {msg, _} -> msg end)}
      end
    end
  end

  # Agents an earlier push declared and this one leaves out. One with a run
  # under way keeps going and is reported; the next push retries it.
  defp archive_undeclared(tenant_id, realm_id, names) do
    Repo.all(
      from a in Agent,
        where: a.tenant_id == ^tenant_id and a.realm_id == ^realm_id and is_nil(a.archived_at) and not is_nil(a.definition_version) and a.name not in ^names
    )
    |> Enum.flat_map(fn agent ->
      case Norns.Agents.archive(tenant_id, agent.id) do
        {:error, :active_run} -> [agent.name]
        _ -> []
      end
    end)
  end

  defp live_agents(tenant_id, realm_id) do
    Repo.all(from a in Agent, where: a.tenant_id == ^tenant_id and a.realm_id == ^realm_id and is_nil(a.archived_at), order_by: a.name)
  end
end
