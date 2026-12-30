defmodule Norns.FaultInjection.RehearsalFilesTest do
  @moduledoc """
  The rehearsal's standalone scripts run under plain `elixir` and halt the
  VM. `mix test` loads every `test/**/*_test.exs`, so none of them may
  match that pattern.
  """

  use ExUnit.Case, async: true

  test "no standalone rehearsal script is picked up by mix test" do
    assert Path.wildcard("test/rehearsal/**/*_test.exs") == []
  end
end
