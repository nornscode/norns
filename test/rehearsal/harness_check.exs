# Offline tests for the rehearsal harness: no Norns, no network.
#
#   docker compose -p norns-fault-injection ... run --rm --no-deps -T app \
#     elixir test/rehearsal/harness_check.exs

# Not named *_test.exs on purpose: `mix test` loads every such file, and
# this one runs ExUnit and halts the VM itself. Loaded by a Mix project
# anyway, it refuses rather than ending that run.
if Process.whereis(Mix.ProjectStack) && Mix.Project.get() do
  raise "test/rehearsal/harness_check.exs is a standalone script: run it with `elixir`, not from a Mix project"
end

System.put_env("REHEARSAL_NO_MAIN", "1")
Code.require_file("harness.exs", __DIR__)
ExUnit.start(autorun: false)

defmodule Rehearsal.HarnessTest do
  use ExUnit.Case, async: false

  alias Rehearsal.Harness

  @long 255_600

  setup do
    on_exit(fn -> :persistent_term.erase({Harness, :api}) end)
  end

  describe "generated work" do
    test "every item's deadline falls inside the duration, for several seeds" do
      for seed <- 1..5 do
        items = Harness.generate(seed, @long, 120)
        late = Enum.reject(items, &(&1["at"] + Harness.deadline_s(&1) <= @long))
        assert late == [], "seed #{seed}: #{length(late)} item(s) due after the run, e.g. #{inspect(Enum.take(late, 2))}"
      end
    end

    test "long approvals and waits are still planned where they fit, and none in the last hour" do
      items = Harness.generate(1, @long, 120)
      assert Enum.any?(items, &(&1["delay"] == 25_200))
      assert Enum.any?(items, &(&1["seconds"] == 3_600))

      tail = Enum.filter(items, &(&1["at"] > @long - 3_600))
      assert Enum.all?(tail, &((&1["delay"] || 0) <= 2_640 and (&1["seconds"] || 0) <= 2_640))
    end

    test "a stale reply and the item it precedes share one conversation, along chains too" do
      chains =
        for seed <- 1..20, reduce: 0 do
          chains ->
            items = Harness.generate(seed, @long, 120)
            by_id = Map.new(items, &{&1["work_id"], &1})

            for %{"stale_to" => prev} = item <- items do
              target = by_id[prev]
              assert target["kind"] == "approve", "seed #{seed}: #{item["work_id"]} is stale to a #{target["kind"]}"
              assert item["after"] == prev
              assert item["conversation"] == target["conversation"],
                     "seed #{seed}: #{item["work_id"]} in #{item["conversation"]}, its stale target #{prev} in #{target["conversation"]}"
            end

            chains + Enum.count(items, &(&1["stale_to"] && by_id[&1["stale_to"]]["stale_to"]))
        end

      # The case the fix is for: a stale item whose target is itself stale.
      assert chains > 0
    end

    test "the plan is the same for the same seed" do
      assert Harness.generate(7, 86_400, 120) == Harness.generate(7, 86_400, 120)
    end
  end

  describe "snapshot" do
    # A fake API with `n` runs: the newest are active, the oldest are the
    # harness's own work, past the newest 5000.
    defp fake_api(runs, opts \\ []) do
      fail = Keyword.get(opts, :fail_ids, [])

      fn :get, path, nil ->
        case URI.parse(path) do
          %URI{path: "/api/v2/runs", query: query} ->
            q = URI.decode_query(query)
            limit = String.to_integer(q["limit"])
            data = runs |> Enum.filter(&(&1["status"] == q["status"])) |> Enum.sort_by(& &1["id"], :desc) |> Enum.take(limit)
            {:ok, 200, %{"data" => data}}

          %URI{path: "/api/v2/runs/" <> id} ->
            id = String.to_integer(id)

            if id in fail,
              do: {:error, :econnrefused},
              else: {:ok, 200, %{"data" => Enum.find(runs, &(&1["id"] == id))}}
        end
      end
    end

    defp runs(total, active) do
      for id <- 1..total do
        %{"id" => id, "status" => if(id > total - active, do: "running", else: "completed"), "parent_run_id" => nil}
      end
    end

    test "has the harness's oldest runs and every active row, past the API's newest 5000" do
      all = runs(6_200, 30) ++ [%{"id" => 6_201, "status" => "completed", "parent_run_id" => 2}]
      :persistent_term.put({Harness, :api}, fake_api(all))

      {snap, cache} = Harness.take_snapshot([1, 2, 3, 6_201], %{})
      ids = Enum.map(snap["data"], & &1["id"])

      assert snap["complete"]
      assert [1, 2, 3, 6_201] -- ids == []
      assert Enum.count(snap["data"], &(&1["status"] == "running")) == 30
      assert Map.keys(cache) |> Enum.sort() == [1, 2, 3, 6_201]
      assert Enum.find(snap["data"], &(&1["id"] == 6_201))["parent_run_id"] == 2
    end

    test "is marked incomplete when a status query comes back full" do
      :persistent_term.put({Harness, :api}, fake_api(runs(5_100, 5_000)))
      {snap, _} = Harness.take_snapshot([1], %{})
      refute snap["complete"]
    end

    test "is marked incomplete when a known run cannot be fetched" do
      :persistent_term.put({Harness, :api}, fake_api(runs(10, 2), fail_ids: [4]))
      {snap, _} = Harness.take_snapshot([3, 4], %{})
      refute snap["complete"]
      assert Enum.map(snap["data"], & &1["id"]) == [3, 9, 10]
    end

    test "serves terminal runs from its cache without asking again" do
      :persistent_term.put({Harness, :api}, fake_api(runs(10, 0), fail_ids: [5]))
      {snap, _} = Harness.take_snapshot([5], %{5 => %{"id" => 5, "status" => "completed"}})
      assert snap["complete"]
    end
  end

  describe "ledger" do
    test "a ledger holding an earlier run is refused" do
      dir = Path.join(System.tmp_dir!(), "rehearsal-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      assert Harness.check_fresh_ledger!(dir) == :ok
      File.write!(Path.join(dir, "done.json"), "{}")
      assert_raise RuntimeError, ~r/done.json/, fn -> Harness.check_fresh_ledger!(dir) end
      File.rm_rf!(dir)
    end
  end
end

ExUnit.run()
|> then(fn %{failures: failures} -> System.halt(if failures == 0, do: 0, else: 1) end)
