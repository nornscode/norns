# Evaluated on the core node by faults.py (`elixir --rpc-eval`), after a
# prefix that binds `conversation` (string), `run_id` (integer) and
# `kill?` (boolean). Also run by test/fault_injection/rehearsal_kill_test.exs.
#
# Finds the subagent processes registered under the conversation key, and
# takes as targets only those parked (`:waiting`) on that run. With `kill?`
# it kills them and checks they are gone. Prints one JSON line:
#   {"found", "states", "targets", "killed", "dead"}
# faults.py treats anything but targets >= 1 and dead == targets as a failure.

pids =
  Registry.select(Norns.SubagentRegistry, [
    {{{:_, :_, :"$1"}, :"$2", :_}, [{:==, :"$1", conversation}], [:"$2"]}
  ])

live =
  Enum.flat_map(pids, fn pid ->
    try do
      state = :sys.get_state(pid, 2_000)
      [{pid, state.status, state.run && state.run.id}]
    catch
      _, _ -> []
    end
  end)

targets = for {pid, :waiting, ^run_id} <- live, do: pid

if kill? do
  Enum.each(targets, &Process.exit(&1, :kill))
end

dead =
  if kill? and targets != [] do
    Enum.reduce_while(1..50, 0, fn _, _ ->
      n = Enum.count(targets, &(not Process.alive?(&1)))
      if n == length(targets), do: {:halt, n}, else: (Process.sleep(20) && {:cont, n})
    end)
  else
    0
  end

IO.puts(
  JSON.encode!(%{
    "found" => length(pids),
    "states" => Enum.map(live, fn {_, status, run} -> "#{status}:#{run}" end),
    "targets" => length(targets),
    "killed" => if(kill?, do: length(targets), else: 0),
    "dead" => dead
  })
)
