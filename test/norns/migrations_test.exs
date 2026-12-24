defmodule Norns.MigrationsTest do
  use ExUnit.Case, async: true

  # Apps that embed Norns run their own migrations in the same version order
  # and use endings 60-99, so theirs never clash with core's.
  test "versions are unique and end in 00-59, like a timestamp's seconds" do
    versions =
      for file <- Path.wildcard("priv/repo/migrations/*.exs") do
        [version, _] = file |> Path.basename() |> String.split("_", parts: 2)
        String.to_integer(version)
      end

    assert versions != []
    assert versions -- Enum.uniq(versions) == []

    assert Enum.filter(versions, &(rem(&1, 100) >= 60)) == [],
           "create migrations with `mix ecto.gen.migration name`"
  end
end
