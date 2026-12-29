defmodule Norns.Runs.Caller do
  @moduledoc """
  Who a run is acting for, stamped by the server when the run starts.

  `Run.origin` records how a run started. The caller is the part of that a
  policy can trust: it is built only from what core itself verified (the API
  key that authenticated the request, the connection and the sender its
  gateway reported, the trigger or hook that fired, the run that launched
  this one), never from a field a client filled in. The one exception is an app's key
  that acts for people: the account trusted it to say which of its own
  signed-in users a message is from, and the id says which key said so. A client's `source`
  label, for example, stays on the origin and never reaches the caller.

      %{
        "kind" => "person" | "agent" | "trigger" | "api",
        "id" => "slack-acme:U123",   # stable within its kind; see below
        "name" => "Dana",            # display only, when known
        "email" => "dana@acme.com",  # app people only: the address the app verified
        "via" => "channel" | "api" | "socket" | "dashboard" | "schedule"
                 | "event" | "webhook" | "launch" | "run" | "ask",
        "shared" => true,            # the message came from a shared channel
        "for" => %{...}              # agent callers: the caller the parent
                                     # run was acting for, already resolved
      }

  Ids by kind:

    * `person`: `"<connection name>:<sender id>"`, from a channel connection,
      or `"<api key name>:<user id>"`, a person signed in to an app whose
      key acts for people (`acts_for_people`), who sent the message there.
    * `agent`: `"subagent:<id>"`, the subagent whose run launched this one
      or whose tool called the API. A run another Agent asked for
      (`ask_agent`, via `ask`) also carries the asking Agent's slug as
      `agent` and the door it asked at as `door`.
    * `trigger`: `"trigger:<id>"` or `"hook:<id>"`.
    * `api`: the API key's name, `"dashboard"` for the dashboard, or
      `"socket"` for the subagent socket.

  An agent caller acts on someone's behalf: `for` carries the caller its
  parent run was acting for, followed through any number of launches, so a
  sub-agent three levels down a colleague's request is still acting for that
  colleague. A schedule an agent set for itself (`schedule` built-in) is a
  `trigger` caller with `for` set the same way, so a reminder acts for
  whoever asked for it. `principal/1` returns that caller; policies match on
  it.

  A retry or a fork acts for whoever the original run acted for.
  """

  alias Norns.Runs.Run

  @kinds ~w(person agent trigger api)

  @doc "The caller kinds."
  def kinds, do: @kinds

  @doc """
  The caller for a run that is about to start from `origin`. `parent` is the
  run the origin names (`origin["run_id"]`), already loaded, or nil.
  """
  @spec from_origin(map() | nil, Run.t() | nil) :: map()
  def from_origin(origin, parent \\ nil)

  def from_origin(%{"kind" => "channel"} = origin, _parent) do
    %{
      "kind" => "person",
      "id" => "#{origin["connection"]}:#{origin["sender"]}",
      "name" => origin["sender_name"],
      "via" => "channel",
      "connection" => origin["connection"],
      "channel" => origin["channel"],
      "shared" => get_in(origin, ["address", "dm"]) != true
    }
    |> compact()
  end

  def from_origin(%{"kind" => kind} = origin, parent) when kind in ["launch", "run", "ask"] do
    case parent do
      %Run{} = parent ->
        %{
          "kind" => "agent",
          "id" => "subagent:#{parent.subagent_id}",
          "via" => kind,
          "run_id" => parent.id,
          "for" => principal(parent.caller)
        }
        |> maybe_put("api_key", kind == "run" && origin["api_key"])
        |> maybe_put("agent", kind == "ask" && origin["agent"])
        |> maybe_put("door", kind == "ask" && origin["door"])
        |> compact()

      nil ->
        %{
          "kind" => "agent",
          "id" => "run:#{origin["run_id"]}",
          "via" => kind,
          "run_id" => origin["run_id"]
        }
        |> compact()
    end
  end

  def from_origin(%{"kind" => kind}, %Run{} = parent) when kind in ["retry", "fork"] do
    case parent.caller do
      %{"kind" => _} = caller -> caller
      # A run from before callers were kept: what its origin says.
      _ -> from_origin(parent.origin || %{}, nil)
    end
  end

  def from_origin(%{"kind" => kind} = origin, parent) when kind in ["schedule", "event"] do
    base = %{
      "kind" => "trigger",
      "id" => "trigger:#{origin["trigger_id"]}",
      "via" => kind,
      "trigger_id" => origin["trigger_id"]
    }

    # A schedule an agent set for itself acts for whoever that run acted for:
    # the owner's reminder can use the owner's tools, a colleague's can't.
    case {origin["scheduled_by_run_id"], parent} do
      {by, %Run{id: by} = parent} -> compact(Map.put(base, "for", principal(parent.caller)))
      _ -> base
    end
  end

  def from_origin(%{"kind" => "webhook"} = origin, _parent) do
    %{
      "kind" => "trigger",
      "id" => "hook:#{origin["hook_id"]}",
      "via" => "webhook",
      "hook_id" => origin["hook_id"]
    }
  end

  # An app's key that acts for people named the person, signed in to the
  # app, that this run is for (`NornsWeb.PersonCaller`). The id hangs off
  # the key's name, so no app can speak for a channel's people or another
  # app's.
  def from_origin(%{"kind" => "api", "person" => %{"id" => id} = person} = origin, _parent) do
    %{
      "kind" => "person",
      "id" => "#{origin["api_key"]}:#{id}",
      "name" => person["name"],
      "email" => person["email"],
      "via" => if(origin["source"] == "socket", do: "socket", else: "api"),
      "api_key" => origin["api_key"]
    }
    |> compact()
  end

  def from_origin(%{"kind" => "api", "source" => "socket"}, _parent) do
    %{"kind" => "api", "id" => "socket", "via" => "socket"}
  end

  def from_origin(%{"kind" => "api"} = origin, _parent) do
    %{"kind" => "api", "id" => origin["api_key"] || "api", "via" => "api"}
  end

  def from_origin(%{"kind" => "dashboard"}, _parent) do
    %{"kind" => "api", "id" => "dashboard", "via" => "dashboard"}
  end

  def from_origin(_origin, _parent), do: %{}

  @doc """
  Who the run is ultimately acting for: the caller itself, or for an agent
  caller, the caller its parent was acting for. Empty when unknown (runs
  from before callers were kept).
  """
  @spec principal(map() | nil) :: map()
  def principal(%{"for" => %{"kind" => _} = for}), do: for
  def principal(%{"kind" => _} = caller), do: Map.delete(caller, "for")
  def principal(_), do: %{}

  @doc "Whether the request reached the run through a shared channel, here or up the launch chain."
  @spec shared?(map() | nil) :: boolean()
  def shared?(caller), do: principal(caller)["shared"] == true

  @doc "A short human label: `Dana (slack-acme:U123)`, `API key fulla-worker`, `trigger:4`."
  @spec label(map() | nil) :: String.t()
  def label(%{"kind" => "person"} = c),
    do: if(c["name"], do: "#{c["name"]} (#{c["id"]})", else: c["id"])

  def label(%{"kind" => "agent", "agent" => agent} = c) when is_binary(agent), do: "#{agent} (#{c["id"]})"
  def label(%{"kind" => "agent"} = c), do: c["id"]
  def label(%{"kind" => "api", "id" => "dashboard"}), do: "dashboard"
  def label(%{"kind" => "api", "id" => "socket"}), do: "socket"
  def label(%{"kind" => "api", "id" => id}), do: "API key #{id}"
  def label(%{"kind" => "trigger", "id" => id}), do: id
  def label(_), do: "unknown"

  defp maybe_put(map, _key, value) when value in [nil, false], do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp compact(map), do: Map.reject(map, fn {_k, v} -> is_nil(v) or v == %{} end)
end
