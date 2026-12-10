defmodule Norns.Runs.StoryTest do
  use Norns.DataCase, async: true

  alias Norns.Runs
  alias Norns.Runs.Story

  defp run(tenant, agent, attrs \\ %{}) do
    {:ok, run} = Runs.create_run(Map.merge(%{tenant_id: tenant.id, agent_id: agent.id, trigger_type: "message", status: "completed"}, attrs))
    run
  end

  test "any run of a request opens the same story, each run under its cause" do
    tenant = create_tenant()
    fulla = create_agent(tenant, %{name: "fulla"})
    reader = create_agent(tenant, %{name: "reader", realm_id: fulla.realm_id})
    reminder = create_agent(tenant, %{name: "reminder", realm_id: fulla.realm_id})

    root = run(tenant, fulla, %{origin: %{"kind" => "api", "source" => "signal"}})
    # A launch from before origins were kept: lineage only.
    read = run(tenant, reader, %{parent_run_id: root.id, depth: 1, trigger_type: "subagent"})
    # A tool started this one through the API: origin, not lineage.
    remind = run(tenant, reminder, %{origin_run_id: root.id, origin: %{"kind" => "run", "run_id" => root.id}})
    again = run(tenant, fulla, %{origin_run_id: remind.id, origin: %{"kind" => "run", "run_id" => remind.id}})
    _unrelated = run(tenant, fulla)

    for r <- [root, read, remind, again] do
      story = Story.for_run(r)
      assert story.root.id == root.id
      assert Enum.map(story.entries, &{&1.run.id, &1.depth}) == [{root.id, 0}, {read.id, 1}, {remind.id, 1}, {again.id, 2}]
      assert Enum.at(story.entries, 1).run.agent.name == "reader"
    end
  end

  test "a run on its own is a story of one" do
    tenant = create_tenant()
    agent = create_agent(tenant)
    r = run(tenant, agent)

    assert [%{run: %{id: id}, depth: 0}] = Story.for_run(r).entries
    assert id == r.id
  end
end
