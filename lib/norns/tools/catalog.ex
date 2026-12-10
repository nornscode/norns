defmodule Norns.Tools.Catalog do
  @moduledoc """
  What tools a subagent in a given account can actually call right now.

  The tool list a subagent is offered is composed from built-ins, the tools an
  subagent was handed directly, and the tools advertised by connected workers,
  deduplicated by name. That composition was previously repeated at each call
  site, which meant a page or an API could describe a tool surface that didn't
  match what subagents were really given. It lives here instead.

  Worker tools are only real while their worker is connected. A tool that
  vanishes when a container restarts is not the same kind of thing as a
  built-in, so `source` is always reported and callers should treat
  `:worker` as conditional.
  """

  alias Norns.Subagents.ToolPolicy
  alias Norns.Tools.Builtins
  alias Norns.Workers.WorkerRegistry

  @doc """
  Tools available to `account_id`, deduplicated by name.

  Precedence: built-ins first, then the subagent's own, then worker. An earlier
  entry shadows a later one with the same name, so a worker cannot displace a
  built-in.

  Options, all of which narrow the list the way dispatch narrows it:

    * `:extra` — tools handed straight to a subagent (its def's own list)
    * `:policy` — a `Norns.Subagents.ToolPolicy`; its allowlist filters
      `:extra` and worker tools, and its `builtins` list filters the
      built-ins. A withheld built-in's name stays reserved: a worker tool by
      that name is not offered in its place, since dispatch would intercept
      it as the built-in
    * `:gard` — worker tools from that gard plus the no-gard workers', the
      gard winning a name collision; each carries the gard dispatch will
      send it to (`Tool.gard`). Without it, no-gard workers' tools only. A
      list offered to a model must only name tools dispatch can reach
    * `:agent` — only worker tools of workers serving that agent (the
      subagent's). Without it, every agent's

  With no options this is the account-wide view a tools page wants. With all
  of them it is exactly what one subagent is offered on its next step — and that
  is the point: a subagent used to compose this itself, so the page could
  describe a tool surface no subagent actually had.
  """
  @spec for_account(term(), keyword()) :: [Norns.Tools.Tool.t()]
  def for_account(account_id, opts \\ []) do
    policy = Keyword.get(opts, :policy, %ToolPolicy{})
    extra = ToolPolicy.filter(policy, Keyword.get(opts, :extra, []))
    worker = ToolPolicy.filter(policy, WorkerRegistry.available_tools(account_id, Keyword.take(opts, [:gard, :agent])))

    builtins = ToolPolicy.filter(policy, Builtins.all())
    others = Enum.reject(extra ++ worker, &Builtins.builtin?(&1.name))

    Enum.uniq_by(builtins ++ others, & &1.name)
  end

  @doc """
  Context a caller needs to interpret an empty or short tool list.

  `workers_connected: 0` means nothing is serving tools *for this account*.

  `llm_available` has wider scope on purpose: LLM dispatch falls back to
  `:default`-account workers, which serve every account, while tool dispatch does
  not. So `workers_connected: 0` alongside `llm_available: true` is coherent,
  not a contradiction — a shared LLM worker can run the subagent's reasoning while
  it has no tools of its own to call.
  """
  @spec availability(term()) :: map()
  def availability(account_id) do
    workers = WorkerRegistry.connected_workers(account_id)

    %{
      workers_connected: length(workers),
      workers: workers,
      llm_available: WorkerRegistry.llm_available?(account_id)
    }
  end

  @doc "Normalize a tool's `source` into a stable string for API output."
  @spec source(Norns.Tools.Tool.t()) :: String.t()
  def source(%{source: :builtin}), do: "builtin"
  def source(%{source: {:remote, _}}), do: "worker"
  def source(_), do: "local"
end
