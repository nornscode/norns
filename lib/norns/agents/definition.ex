defmodule Norns.Agents.Definition do
  @moduledoc """
  An agent's subagents declared in one definition and pushed whole.

      %{
        "subagents" => [
          %{"name" => "fulla", "system_prompt" => "...", "model" => "...",
            "model_config" => %{...}, "max_steps" => 50, "family" => nil},
          ...
        ],
        "channels" => [
          %{"name" => "signal", "to" => ["fulla", "fulla-social"]},
          %{"name" => "slack", "connection" => "deeptree-slack", "subagent" => "fulla",
            "match" => %{"dm" => true}}
        ],
        "doors" => [
          %{"name" => "family", "subagent" => "fulla-family"}
        ]
      }

  A push creates or updates each declared subagent and archives the subagents an
  earlier push declared that this one leaves out (a subagent made some other
  way is never touched; one with a run under way is kept, and reported).
  When the definition differs from the agent's latest version, it is stored
  as the next version with a diff; a push that changes nothing makes no
  version. Subagents record the version they were last declared in, and runs
  the version their subagent was on.

  Channels are the ways in. One the app runs itself (a Signal bridge, a web
  page) is a label. One that names a `connection` is a binding: Norns routes
  that connection's messages to its `subagent` and sends the replies back
  (`Norns.Connections`). Schedules and webhooks stay triggers and hooks.

  Doors are the ways in for other Agents: each names the subagent that
  answers another Agent's `ask_agent`. Only a declared door can be granted
  (`Norns.Agents.Grants`); a door left out of a later push stops answering.
  """

  import Ecto.Query

  alias Norns.Subagents.Subagent
  alias Norns.Agents.{Agent, Version}
  alias Norns.Repo

  @fields ~w(system_prompt model purpose max_steps model_config tools_config family role)
  # A field left out takes its default, except purpose and role: those are
  # also set on the dashboard (a pinned role), and a push that doesn't name
  # them leaves them as they are.
  @defaults %{"model" => "claude-sonnet-5", "max_steps" => 50, "model_config" => %{}, "tools_config" => %{}, "family" => nil}

  @doc """
  Push `params` as the definition of `agent`. `{:ok, result}` with the
  version number, whether it changed, the diff, the live subagents and any kept
  because a run was under way; or `{:error, errors}`, a map of field to
  messages, with nothing written.

  `source:` is who pushes: `"code"` (an app, the default) or `"norns"`
  (MCP). A push from code to an Agent whose `definition_owner` is
  `"norns"` writes nothing and returns `{:ok, %{skipped: reason, version:
  latest}}`, so an app restart can't undo an edit made in Norns. It is not
  an error, so an app's worker still starts and serves its tools.
  """
  def push(account_id, agent, params, opts \\ [])

  def push(account_id, %Agent{definition_owner: "norns"} = agent, params, opts) when is_map(params) do
    if Keyword.get(opts, :source, "code") == "code" do
      latest = latest(agent.id)
      {:ok, %{skipped: "definition is edited in Norns", version: latest && latest.number}}
    else
      do_push(account_id, agent, params)
    end
  end

  def push(account_id, %Agent{} = agent, params, _opts) when is_map(params), do: do_push(account_id, agent, params)

  defp do_push(account_id, agent, params) do
    with {:ok, definition} <- normalize(params),
         :ok <- check_connections(account_id, agent, definition) do
      Repo.transaction(fn ->
        latest = latest(agent.id)
        previous = (latest && latest.definition) || %{"subagents" => [], "channels" => [], "doors" => []}
        diff = diff(previous, definition)
        changed? = latest == nil or diff != empty_diff()

        number =
          if changed? do
            number = ((latest && latest.number) || 0) + 1

            Repo.insert!(%Version{account_id: account_id, agent_id: agent.id, number: number, definition: definition, diff: diff})

            number
          else
            latest.number
          end

        case apply_subagents(account_id, agent, definition, number) do
          {:ok, kept} ->
            %{version: number, changed: changed?, diff: diff, kept: kept, subagents: live_subagents(account_id, agent.id)}

          {:error, errors} ->
            Repo.rollback(errors)
        end
      end)
    end
  end

  @doc "The agent's latest version, or nil."
  def latest(agent_id) do
    Repo.one(from v in Version, where: v.agent_id == ^agent_id, order_by: [desc: v.number], limit: 1)
  end

  @doc "The agent's versions, newest first."
  def list_versions(agent_id, limit \\ 50) do
    Repo.all(from v in Version, where: v.agent_id == ^agent_id, order_by: [desc: v.number], limit: ^limit)
  end

  @doc "The channels the agent's latest version declares."
  def channels(agent_id) do
    case latest(agent_id) do
      %Version{definition: %{"channels" => channels}} -> channels
      _ -> []
    end
  end

  @doc "The doors the agent's latest version declares: `[%{\"name\", \"subagent\"}]`."
  def doors(agent_id) do
    case latest(agent_id) do
      %Version{definition: %{"doors" => doors}} when is_list(doors) -> doors
      _ -> []
    end
  end

  # -- normalizing ------------------------------------------------------------

  defp normalize(params) do
    children = Map.get(params, "subagents")
    channels = Map.get(params, "channels", [])
    doors = Map.get(params, "doors") || []

    cond do
      not is_list(children) or children == [] ->
        {:error, %{subagents: ["must be a non-empty list"]}}

      not is_list(channels) ->
        {:error, %{channels: ["must be a list"]}}

      not is_list(doors) ->
        {:error, %{doors: ["must be a list"]}}

      true ->
        with {:ok, children} <- normalize_subagents(children),
             names = MapSet.new(children, & &1["name"]),
             {:ok, channels} <- normalize_channels(channels, names),
             {:ok, doors} <- normalize_doors(doors, names) do
          definition = %{"subagents" => children, "channels" => channels}
          # Left out when there are none, so a definition without doors
          # stores (and diffs) exactly as it did before doors existed.
          {:ok, if(doors == [], do: definition, else: Map.put(definition, "doors", doors))}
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
          to = ch |> Map.get("to", []) |> List.wrap() |> Enum.filter(&is_binary/1)

          with {:ok, binding} <- normalize_binding(name, ch, to) do
            to = Enum.sort(Enum.uniq(to ++ List.wrap(binding["subagent"])))

            case Enum.reject(to, &MapSet.member?(names, &1)) do
              [] -> {:ok, Map.merge(%{"name" => name, "to" => to}, binding)}
              unknown -> {:error, "channel #{name} reaches undeclared subagents: #{Enum.join(unknown, ", ")}"}
            end
          end

        _ ->
          {:error, "every channel needs a name"}
      end)

    case for({:error, msg} <- result, do: msg) do
      [] -> {:ok, result |> Enum.map(fn {:ok, ch} -> ch end) |> Enum.sort_by(& &1["name"])}
      messages -> {:error, %{channels: messages}}
    end
  end

  @door_name ~r/^[a-z0-9][a-z0-9_-]{0,62}$/

  defp normalize_doors(list, names) do
    result =
      Enum.map(list, fn
        %{"name" => name, "subagent" => sub} when is_binary(name) and is_binary(sub) ->
          cond do
            not Regex.match?(@door_name, name) -> {:error, "door #{inspect(name)}: lowercase letters, digits, - and _"}
            not MapSet.member?(names, sub) -> {:error, "door #{name} opens on undeclared subagent #{sub}"}
            true -> {:ok, %{"name" => name, "subagent" => sub}}
          end

        _ ->
          {:error, "every door needs a name and a subagent"}
      end)

    doors = for {:ok, d} <- result, do: d
    dupes = (Enum.map(doors, & &1["name"]) -- Enum.uniq(Enum.map(doors, & &1["name"]))) |> Enum.uniq()

    case for({:error, msg} <- result, do: msg) ++ Enum.map(dupes, &"door #{&1} appears twice") do
      [] -> {:ok, Enum.sort_by(doors, & &1["name"])}
      messages -> {:error, %{doors: messages}}
    end
  end

  # A channel that names a connection is a binding: the connection's
  # messages that fit `match` start runs on `subagent` (which defaults to the
  # channel's only `to`). See `Norns.Connections.Router`.
  @match_keys ~w(dm chats mention senders)
  @conversations ~w(thread chat sender)

  defp normalize_binding(_name, %{"connection" => nil}, _to), do: {:ok, %{}}
  defp normalize_binding(_name, ch, _to) when not is_map_key(ch, "connection"), do: {:ok, %{}}

  defp normalize_binding(name, %{"connection" => connection} = ch, to) when is_binary(connection) and connection != "" do
    subagent =
      case {Map.get(ch, "subagent"), Enum.uniq(to)} do
        {sub, _} when is_binary(sub) and sub != "" -> sub
        {nil, [only]} -> only
        _ -> nil
      end

    match = Map.get(ch, "match") || %{}
    conversation = Map.get(ch, "conversation")

    cond do
      subagent == nil ->
        {:error, "channel #{name} names a connection, so it needs a subagent to start runs on"}

      not is_map(match) or Enum.any?(Map.keys(match), &(&1 not in @match_keys)) ->
        {:error, "channel #{name}: match takes #{Enum.join(@match_keys, ", ")}"}

      not valid_match?(match) ->
        {:error, "channel #{name}: dm and mention are true or false; chats and senders are lists of strings"}

      conversation != nil and conversation not in @conversations ->
        {:error, "channel #{name}: conversation is one of #{Enum.join(@conversations, ", ")}"}

      true ->
        binding = %{"connection" => connection, "subagent" => subagent, "match" => match}
        {:ok, if(conversation, do: Map.put(binding, "conversation", conversation), else: binding)}
    end
  end

  defp normalize_binding(name, _ch, _to), do: {:error, "channel #{name}: connection must be a connection's name"}

  defp valid_match?(match) do
    Enum.all?(match, fn
      {k, v} when k in ["dm", "mention"] -> is_boolean(v)
      {_k, v} -> is_list(v) and Enum.all?(v, &is_binary/1)
    end)
  end

  # Every connection a channel names must be one this agent may bind.
  defp check_connections(account_id, agent, definition) do
    problems =
      for %{"connection" => name} = ch <- definition["channels"],
          problem = connection_problem(account_id, agent, name),
          do: "channel #{ch["name"]}: #{problem}"

    if problems == [], do: :ok, else: {:error, %{channels: problems}}
  end

  defp connection_problem(account_id, agent, name) do
    case Norns.Connections.get_connection(account_id, name) do
      nil -> "no connection named #{name}"
      connection -> if Norns.Connections.bindable?(connection, agent.id), do: nil, else: "connection #{name} belongs to another agent"
    end
  end

  # -- diff -------------------------------------------------------------------

  defp empty_diff, do: %{"added" => [], "removed" => [], "changed" => %{}, "channels_added" => [], "channels_removed" => []}

  # Doors join the diff only when there are some, so diffs of agents without
  # doors read as they did before.
  defp doors_diff(previous, current) do
    before = previous["doors"] || []
    now = current["doors"] || []

    %{"doors_added" => Enum.map(now -- before, & &1["name"]), "doors_removed" => Enum.map(before -- now, & &1["name"])}
    |> Map.reject(fn {_k, v} -> v == [] end)
  end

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
    |> Map.merge(doors_diff(previous, current))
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
        Enum.map(diff["channels_removed"] || [], &"channel #{&1} removed") ++
        Enum.map(diff["doors_added"] || [], &"door #{&1} added") ++
        Enum.map(diff["doors_removed"] || [], &"door #{&1} removed")

    if parts == [], do: "first version", else: Enum.join(parts, "; ")
  end

  defp listed(_verb, names) when names in [nil, []], do: []
  defp listed(verb, names), do: ["#{verb} #{Enum.join(names, ", ")}"]

  # -- applying ---------------------------------------------------------------

  defp apply_subagents(account_id, agent, definition, number) do
    names = Enum.map(definition["subagents"], & &1["name"])

    # A live subagent anywhere in the account holds its name; an archived one
    # holds it only in its own agent, where the push brings it back. Live
    # rows sort last so they win, then the latest archived.
    existing =
      Repo.all(
        from a in Subagent,
          where: a.account_id == ^account_id and a.name in ^names and (is_nil(a.archived_at) or a.agent_id == ^agent.id),
          order_by: [asc_nulls_last: a.archived_at]
      )
      |> Map.new(&{&1.name, &1})

    elsewhere = for {name, %Subagent{agent_id: r}} <- existing, r != agent.id, do: name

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
              %Subagent{}
              |> Subagent.changeset(Map.merge(attrs, %{"account_id" => account_id, "agent_id" => agent.id, "status" => "idle"}))
              |> Repo.insert()

            subagent ->
              subagent
              |> Subagent.changeset(attrs)
              |> Repo.update()
          end
        end)

      case for({:error, cs} <- results, do: cs) do
        [] -> {:ok, archive_undeclared(account_id, agent.id, names)}
        [cs | _] -> {:error, Ecto.Changeset.traverse_errors(cs, fn {msg, _} -> msg end)}
      end
    end
  end

  # Subagents an earlier push declared and this one leaves out. One with a run
  # under way keeps going and is reported; the next push retries it.
  defp archive_undeclared(account_id, agent_id, names) do
    Repo.all(
      from a in Subagent,
        where: a.account_id == ^account_id and a.agent_id == ^agent_id and is_nil(a.archived_at) and not is_nil(a.definition_version) and a.name not in ^names
    )
    |> Enum.flat_map(fn subagent ->
      case Norns.Subagents.archive(account_id, subagent.id) do
        {:error, :active_run} -> [subagent.name]
        _ -> []
      end
    end)
  end

  defp live_subagents(account_id, agent_id) do
    Repo.all(from a in Subagent, where: a.account_id == ^account_id and a.agent_id == ^agent_id and is_nil(a.archived_at), order_by: a.name)
  end
end
