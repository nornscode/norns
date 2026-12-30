defmodule Norns.FaultInjection.RehearsalKillTest do
  @moduledoc """
  The rehearsal's `kill_subagent` fault (test/rehearsal/kill_subagent.exs)
  run against a real parked subagent, without the rehearsal stack. It must
  kill only a process parked on the run it was given, confirm the kill,
  and report an empty selection as such.
  """

  use Norns.DataCase, async: false

  import ExUnit.CaptureIO
  import Norns.FaultInjection
  alias Norns.FaultInjection.Script

  @script Path.expand("../rehearsal/kill_subagent.exs", __DIR__)

  setup do
    setup_env()
  end

  defp run_script(conversation, run_id, kill?) do
    prefix =
      "conversation = #{inspect(conversation)}; run_id = #{inspect(run_id)}; kill? = #{kill?}\n"

    capture_io(fn -> Code.eval_string(prefix <> File.read!(@script), [], file: @script) end)
    |> String.split("\n", trim: true)
    |> List.last()
    |> JSON.decode!()
  end

  defp parked(fi, key) do
    Script.push(fi.script, [Script.ask("ask_1", "Approve?"), Script.text("approved")])
    start_worker(fi)
    run_id = send_message(fi, "ask me", key)
    wait_status(run_id, "waiting")
    run_id
  end

  test "kills the process parked on the run, and confirms it is gone", fi do
    run_id = parked(fi, "rk-live")
    pid = subagent_pid(fi, "rk-live")

    assert %{"found" => 1, "targets" => 1, "killed" => 0} = run_script("rk-live", run_id, false)
    assert Process.alive?(pid)

    assert %{"targets" => 1, "killed" => 1, "dead" => 1} = run_script("rk-live", run_id, true)
    refute Process.alive?(pid)
  end

  test "an unknown conversation selects nothing and kills nothing", fi do
    _run_id = parked(fi, "rk-other")

    assert %{"found" => 0, "targets" => 0, "killed" => 0, "dead" => 0} =
             run_script("rk-missing", 1, true)

    assert Process.alive?(subagent_pid(fi, "rk-other"))
  end

  test "a process on the conversation that is not parked on the given run is left alone", fi do
    run_id = parked(fi, "rk-wrong-run")
    pid = subagent_pid(fi, "rk-wrong-run")

    assert %{"found" => 1, "targets" => 0, "killed" => 0, "states" => [state]} =
             run_script("rk-wrong-run", run_id + 1_000, true)

    assert state == "waiting:#{run_id}"
    assert Process.alive?(pid)
  end
end
