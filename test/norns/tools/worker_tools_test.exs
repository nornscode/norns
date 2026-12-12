defmodule Norns.Tools.WorkerToolsTest do
  use Norns.DataCase, async: true

  alias Norns.Tools.WorkerTools

  defp tool_def(name, extra \\ %{}), do: Map.merge(%{"name" => name, "description" => name, "input_schema" => %{}}, extra)

  test "records what a worker advertised and drops what it stopped advertising" do
    account = create_account()

    :ok = WorkerTools.record(account.id, "w1", [tool_def("a", %{"pack" => "coding"}), tool_def("b")], gard: 4, agents: [9])
    [a, b] = WorkerTools.list(account.id)
    assert %{name: "a", pack: "coding", gard_id: 4, agent_ids: [9]} = a
    assert b.name == "b"

    :ok = WorkerTools.record(account.id, "w1", [tool_def("a", %{"pack" => "coding"})])
    assert [%{name: "a", first_seen_at: first, agent_ids: nil}] = WorkerTools.list(account.id)
    assert first == a.first_seen_at
  end

  test "touch moves last_seen_at for that worker only" do
    account = create_account()
    :ok = WorkerTools.record(account.id, "w1", [tool_def("a")])
    :ok = WorkerTools.record(account.id, "w2", [tool_def("a")])
    [before1, before2] = WorkerTools.list(account.id)

    :ok = WorkerTools.touch(account.id, "w1")
    [after1, after2] = WorkerTools.list(account.id)

    assert DateTime.compare(after1.last_seen_at, before1.last_seen_at) == :gt
    assert after2.last_seen_at == before2.last_seen_at
  end

  test "the same definition hashes the same; a different one does not" do
    assert WorkerTools.definition_hash(tool_def("a")) == WorkerTools.definition_hash(tool_def("a"))
    refute WorkerTools.definition_hash(tool_def("a")) == WorkerTools.definition_hash(tool_def("a", %{"pack" => "x"}))
  end
end
