defmodule Norns.DataCase do
  @moduledoc "Test case template for tests that need database access."

  use ExUnit.CaseTemplate

  using do
    quote do
      alias Norns.Repo
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Norns.DataCase
    end
  end

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Norns.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)

    # Allow DynamicSupervisor-spawned processes to use the sandbox
    unless tags[:async] do
      Ecto.Adapters.SQL.Sandbox.mode(Norns.Repo, {:shared, self()})
    end

    :ok
  end

  @doc "Create a default account for tests."
  def create_account(attrs \\ %{}) do
    {:ok, account} =
      Norns.Accounts.create_account(
        Map.merge(
          %{name: "Test Tenant", slug: "test-#{System.unique_integer([:positive])}"},
          attrs
        )
      )

    account
  end

  @doc "Create a test subagent."
  def create_subagent(account, attrs \\ %{}) do
    {:ok, subagent} =
      Norns.Subagents.create_subagent(
        Map.merge(
          %{
            account_id: account.id,
            name: "test-agent-#{System.unique_integer([:positive])}",
            system_prompt: "You are a test agent.",
            status: "idle"
          },
          attrs
        )
      )

    subagent
  end
end
