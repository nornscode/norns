defmodule Norns.Runs.StoryTest do
  use Norns.DataCase, async: true

  alias Norns.Runs
  alias Norns.Runs.Story

  defp run(account, subagent, attrs \\ %{}) do
    {:ok, run} = Runs.create_run(Map.merge(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "message", status: "completed"}, attrs))
    run
  end

  test "any run of a request opens the same story, each run under its cause" do
    account = create_account()
    fulla = create_subagent(account, %{name: "fulla"})
    reader = create_subagent(account, %{name: "reader", agent_id: fulla.agent_id})
    reminder = create_subagent(account, %{name: "reminder", agent_id: fulla.agent_id})

    root = run(account, fulla, %{origin: %{"kind" => "api", "source" => "signal"}})
    # A launch from before origins were kept: lineage only.
    read = run(account, reader, %{parent_run_id: root.id, depth: 1, trigger_type: "subagent"})
    # A tool started this one through the API: origin, not lineage.
    remind = run(account, reminder, %{origin_run_id: root.id, origin: %{"kind" => "run", "run_id" => root.id}})
    again = run(account, fulla, %{origin_run_id: remind.id, origin: %{"kind" => "run", "run_id" => remind.id}})
    _unrelated = run(account, fulla)

    for r <- [root, read, remind, again] do
      story = Story.for_run(r)
      assert story.root.id == root.id
      assert Enum.map(story.entries, &{&1.run.id, &1.depth}) == [{root.id, 0}, {read.id, 1}, {remind.id, 1}, {again.id, 2}]
      assert Enum.at(story.entries, 1).run.subagent.name == "reader"
    end
  end

  test "a run on its own is a story of one" do
    account = create_account()
    subagent = create_subagent(account)
    r = run(account, subagent)

    assert [%{run: %{id: id}, depth: 0}] = Story.for_run(r).entries
    assert id == r.id
  end
end
