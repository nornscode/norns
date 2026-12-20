defmodule Norns.Subagents.ContextWindowTest do
  use ExUnit.Case, async: true

  alias Norns.Subagents.ContextWindow

  defp history(n), do: Enum.map(1..n, &%{role: "user", content: "m#{&1}"})

  defp sent(n, window), do: ContextWindow.apply(history(n), window)

  test "a history within the window is sent whole" do
    assert sent(10, 10) == history(10)
    assert sent(3, 10) == history(3)
    assert ContextWindow.apply([], 10) == []
  end

  test "the window is a floor: between it and one and a half times it" do
    for n <- 10..200 do
      count = length(sent(n, 10))
      assert count >= 10 and count < 15, "#{n} messages sent #{count}"
      assert sent(n, 10) == Enum.take(history(n), -count)
    end
  end

  test "the front holds still for half a window of new messages" do
    # What a run's steps are sent as the history grows: each list starts where
    # the last did, so it reads back from a prompt cache, except at a drop.
    fronts = for n <- 100..139, do: hd(sent(n, 20)).content
    assert length(Enum.dedup(fronts)) == 4
    assert Enum.frequencies(fronts) |> Map.values() |> Enum.uniq() == [10]

    for n <- 100..108 do
      assert List.starts_with?(sent(n + 1, 20), sent(n, 20))
    end
  end

  test "a window too small to halve drops one message at a time" do
    assert length(sent(5, 1)) == 1
    assert length(sent(6, 1)) == 1
    assert Enum.map(sent(7, 2), & &1.content) == ["m6", "m7"]
  end

  test "a cut never splits a tool call from its results" do
    messages = [
      %{role: "user", content: "go"},
      %{role: "assistant", content: "", tool_calls: [%{id: "a"}, %{id: "b"}]},
      %{role: "tool", tool_call_id: "a", content: "1"},
      %{role: "tool", tool_call_id: "b", content: "2"},
      %{role: "assistant", content: "done"}
    ]

    # A window of two would cut at the second result; it backs up to the call.
    # The task ("go") is kept in front of it.
    assert ContextWindow.drop(messages, 2) == 1
    assert Enum.map(ContextWindow.apply(messages, 2), & &1.role) == ["user", "assistant", "tool", "tool", "assistant"]
    assert ContextWindow.pair_boundary(messages, 2) == 1
    assert ContextWindow.pair_boundary(messages, 4) == 4
    assert ContextWindow.pair_boundary(messages, 0) == 0
  end

  test "the task stays at the front when a run's tool calls fill the window" do
    earlier = Enum.map(1..6, &%{role: "assistant", content: "old#{&1}"})
    task = %{role: "user", content: "find shops open Sunday"}

    work =
      Enum.flat_map(1..15, fn i ->
        [%{role: "assistant", content: "", tool_calls: [%{id: "t#{i}"}]}, %{role: "tool", tool_call_id: "t#{i}", content: "r#{i}"}]
      end)

    messages = earlier ++ [task] ++ work
    sent = ContextWindow.apply(messages, 10)

    assert hd(sent) == task
    assert tl(sent) == Enum.drop(messages, ContextWindow.drop(messages, 10))
    assert hd(tl(sent)).role == "assistant"

    # Context handed to a launched run is not the task.
    inherited = [%{role: "user", kind: "inherited_context", content: "ctx"}] ++ work
    refute Enum.any?(ContextWindow.apply(inherited, 10), &(&1[:kind] == "inherited_context"))
  end

  test "the task inside the window is not repeated" do
    messages = Enum.map(1..30, &%{role: "assistant", content: "a#{&1}"}) ++ [%{role: "user", content: "now"}]
    assert ContextWindow.apply(messages, 10) == Enum.drop(messages, ContextWindow.drop(messages, 10))
  end
end
