defmodule Norns.TestSandbox do
  @moduledoc """
  Database sandbox setup shared by the test case templates.

  A sync test shares its sandbox with everything the app starts on its
  behalf: subagent processes, the worker registry's bookkeeping tasks,
  webhook deliveries. Those outlive the test process, so once the sandbox
  owner goes they crash or log ownership errors that have nothing to do
  with the test. On exit we stop them first, while the sandbox is still
  there, and only then let the owner go.
  """

  alias Ecto.Adapters.SQL.Sandbox

  def setup(tags) do
    pid = Sandbox.start_owner!(Norns.Repo, shared: not tags[:async])
    ExUnit.Callbacks.on_exit(fn -> Sandbox.stop_owner(pid) end)

    unless tags[:async] do
      Sandbox.mode(Norns.Repo, {:shared, self()})
      # on_exit callbacks run last-registered first, so this runs before
      # the owner stops.
      ExUnit.Callbacks.on_exit(&stop_app_processes/0)
    end

    :ok
  end

  # Only safe for sync tests: no other test is running, so every subagent
  # process and background task belongs to the test that just finished.
  defp stop_app_processes do
    # Deaths and attempts from this test are no business of the next.
    Norns.Subagents.Recovery.reset()

    for {_, pid, _, _} <- DynamicSupervisor.which_children(Norns.SubagentSupervisor),
        is_pid(pid) do
      # Suspend first so the process stops between callbacks, never in
      # the middle of a query (which logs a disconnect).
      try do
        :sys.suspend(pid)
      catch
        :exit, _ -> :ok
      end

      DynamicSupervisor.terminate_child(Norns.SubagentSupervisor, pid)
    end

    # Let the registry handle the disconnects of the test's worker
    # sockets, which start the tasks awaited below.
    :sys.get_state(Norns.Workers.WorkerRegistry)
    await_tasks(Process.whereis(Norns.TaskSupervisor))
  end

  defp await_tasks(nil), do: :ok

  defp await_tasks(sup) do
    sup
    |> Task.Supervisor.children()
    |> Enum.map(&Process.monitor/1)
    |> Enum.each(fn ref ->
      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        1_000 -> Process.demonitor(ref, [:flush])
      end
    end)
  end
end
