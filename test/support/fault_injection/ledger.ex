defmodule Norns.FaultInjection.Ledger do
  @moduledoc """
  What the workers actually did, kept outside the runtime.

  The runtime's own event log is the thing under test, so it cannot also be
  the witness. A ledger is a public ETS table owned by a process of its own,
  linked to nothing in Norns: it outlives every worker, subagent process and
  registry the tests kill. Workers write to it as they act; tests count from
  it.

  Entries are `{seq, kind, attrs}` with `kind` one of `:llm_request`,
  `:effect`, `:duplicate`, `:delivery` (a tool task arrived, before any
  effect).
  """

  defstruct [:table, :owner]

  def start do
    parent = self()

    owner =
      spawn(fn ->
        table = :ets.new(:fault_ledger, [:ordered_set, :public])
        send(parent, {:ledger_table, self(), table})

        receive do
          :stop -> :ok
        end
      end)

    receive do
      {:ledger_table, ^owner, table} -> %__MODULE__{table: table, owner: owner}
    after
      1_000 -> raise "ledger did not start"
    end
  end

  def stop(%__MODULE__{owner: owner}), do: send(owner, :stop)

  def record(%__MODULE__{table: table}, kind, attrs) do
    :ets.insert(table, {System.unique_integer([:monotonic, :positive]), kind, Map.new(attrs)})
    :ok
  end

  def entries(%__MODULE__{table: table}, kind \\ nil) do
    table
    |> :ets.tab2list()
    |> Enum.filter(fn {_, k, _} -> is_nil(kind) or k == kind end)
    |> Enum.map(fn {_, k, attrs} -> Map.put(attrs, :kind, k) end)
  end

  def count(ledger, kind, filter \\ fn _ -> true end) do
    ledger |> entries(kind) |> Enum.count(filter)
  end

  @doc "The result of the first effect done under `key`, if any: what a durable deduplicating worker remembers."
  def effect_for_key(_ledger, nil), do: nil

  def effect_for_key(ledger, key) do
    ledger |> entries(:effect) |> Enum.find(&(&1.idempotency_key == key))
  end
end
