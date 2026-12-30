#!/usr/bin/env python3
"""Offline tests for the rehearsal's host tools: reconcile.py, faults.py
and smoke.sh. No Docker, no Norns: smoke.sh runs against stub commands.

    python3 -I test/rehearsal/test_rehearsal.py
"""

import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import types
import unittest
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone

# Loading reconcile.py and faults.py must not leave __pycache__ in the tree.
sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, f"{name}.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


reconcile = load("reconcile")
faults = load("faults")

T0 = datetime(2026, 1, 1, tzinfo=timezone.utc)


def iso(s):
    return (T0 + timedelta(seconds=s)).isoformat()


class Ledger:
    """A consistent, passing ledger and snapshot, for tests to break."""

    def __init__(self, d):
        self.d = d
        self.plan = {"started_at": iso(0), "items": [
            {"work_id": "e1", "kind": "effect", "at": 0, "deadline_s": 900, "expect_effects": 1},
            {"work_id": "a1", "kind": "approve", "at": 0, "delay": 30, "duplicate": True, "deadline_s": 930, "expect_effects": 1},
            {"work_id": "s1", "kind": "approve", "at": 5, "delay": 30, "stale_to": "a1", "conversation": "pair-1", "deadline_s": 930, "expect_effects": 1},
            {"work_id": "d1", "kind": "delegate", "at": 5, "deadline_s": 900, "expect_effects": 1},
        ]}
        self.expected = []
        for n, item in enumerate(self.plan["items"], start=1):
            self.expected += [{"ts": iso(1), "work_id": item["work_id"], "kind": item["kind"], "expect_effects": 1, "deadline": iso(1000)},
                              {"ts": iso(2), "work_id": item["work_id"], "run_id": n}]
        self.effects = [
            {"ts": iso(10), "work_id": "e1", "run_id": 1, "idempotency_key": "k1", "tool": "ledger_effect"},
            {"ts": iso(60), "work_id": "a1", "run_id": 2, "idempotency_key": "k2", "tool": "ledger_effect"},
            {"ts": iso(70), "work_id": "s1", "run_id": 3, "idempotency_key": "k3", "tool": "ledger_effect"},
            {"ts": iso(80), "work_id": "d1", "run_id": 5, "idempotency_key": "k4", "tool": "ledger_effect"},
        ]
        self.replies = [
            {"ts": iso(50), "work_id": "a1", "run_id": 2, "intent": "answer", "http_status": 202},
            {"ts": iso(51), "work_id": "a1", "run_id": 2, "intent": "duplicate", "http_status": 409},
            {"ts": iso(55), "work_id": "s1", "run_id": 2, "open_run_id": 3, "intent": "stale", "http_status": 409},
            {"ts": iso(65), "work_id": "s1", "run_id": 3, "intent": "answer", "http_status": 202},
        ]
        self.beats = [{"ts": iso(s), "source": src} for s in range(0, 600, 60) for src in ("steward", "harness")]
        self.faults = [{"ts": iso(100), "fault": "restart_core", "fault_id": "f1"},
                       {"ts": iso(110), "fault_done": "restart_core", "fault_id": "f1"}]
        self.observations = [{"ts": iso(100), "event": "api_down"}, {"ts": iso(105), "event": "api_up"}]
        self.done = {"ts": iso(590), "why": "all work finished", "open": []}
        self.runs = [{"id": i, "status": "completed", "parent_run_id": None} for i in range(1, 5)]
        self.runs.append({"id": 5, "status": "completed", "parent_run_id": 4})
        self.snapshot = {"taken_at": iso(600), "complete": True, "data": self.runs}

    def write(self):
        def jsonl(name, rows):
            with open(os.path.join(self.d, name), "w") as f:
                f.writelines(json.dumps(r) + "\n" for r in rows)

        if self.plan is not None:
            with open(os.path.join(self.d, "plan.json"), "w") as f:
                json.dump(self.plan, f)
        if self.done is not None:
            with open(os.path.join(self.d, "done.json"), "w") as f:
                json.dump(self.done, f)
        jsonl("expected.jsonl", self.expected)
        jsonl("effects.jsonl", self.effects)
        jsonl("replies.jsonl", self.replies)
        jsonl("heartbeat.jsonl", self.beats)
        jsonl("faults.jsonl", self.faults)
        jsonl("observations.jsonl", self.observations)

    def check(self, **opts):
        self.write()
        return reconcile.reconcile(self.d, self.snapshot, heartbeat_every=60, **opts)


class ReconcileTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.l = Ledger(self.tmp)

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def failing(self, report, needle):
        self.assertFalse(report["ok"])
        self.assertTrue(any(needle in f for f in report["failures"]), (needle, report["failures"]))

    def test_a_consistent_ledger_passes(self):
        report = self.l.check(final=True)
        self.assertTrue(report["ok"], report["failures"])
        self.assertEqual(report["longest_recovery_s"], 20)
        self.assertEqual(report["api_outages_s"], [5])

    def test_an_empty_ledger_fails_at_final(self):
        report = reconcile.reconcile(self.tmp, {"taken_at": iso(600), "complete": True, "data": []}, heartbeat_every=60, final=True)
        self.failing(report, "no plan.json")
        self.failing(report, "had not finished")

    def test_a_plan_with_no_beats_or_work_fails_without_since(self):
        self.l.expected, self.l.effects, self.l.replies, self.l.beats = [], [], [], []
        report = self.l.check(final=True)
        self.failing(report, "missing steward heartbeats")
        self.failing(report, "missing harness heartbeats")
        self.failing(report, "not sent by the end")

    def test_a_running_approval_with_no_effect_fails_at_final_even_before_its_deadline(self):
        self.l.runs[1]["status"] = "running"
        self.l.effects = [e for e in self.l.effects if e["work_id"] != "a1"]
        report = self.l.check(final=True)
        self.failing(report, "not terminal at the end")
        self.failing(report, "missing effects")

    def test_an_effect_by_another_run_fails(self):
        self.l.effects[0]["run_id"] = 2
        report = self.l.check(final=True)
        self.failing(report, "not their work item's")
        self.failing(report, "missing effects")

    def test_a_delegation_child_of_another_parent_fails(self):
        self.l.runs[4]["parent_run_id"] = 1
        self.failing(self.l.check(final=True), "not their work item's")

    def test_a_keyed_effect_for_unplanned_work_fails(self):
        self.l.effects.append({"ts": iso(90), "work_id": "ghost", "run_id": 99, "idempotency_key": "kg"})
        self.failing(self.l.check(final=True), "never planned")

    # -- the reviewer's mutations of a passing ledger (review of aca8699) --

    def test_a_direct_effect_from_a_child_of_its_run_fails(self):
        self.l.runs.append({"id": 6, "status": "completed", "parent_run_id": 1})
        self.l.effects[0]["run_id"] = 6
        report = self.l.check(final=True)
        self.failing(report, "not their work item's")
        self.failing(report, "missing effects")

    def test_a_delegated_effect_by_the_parent_itself_fails(self):
        self.l.effects[3]["run_id"] = 4
        report = self.l.check(final=True)
        self.failing(report, "not their work item's")
        self.failing(report, "missing effects")

    def test_a_delegated_child_still_running_at_the_end_fails(self):
        self.l.runs[4]["status"] = "running"
        report = self.l.check(final=True)
        self.failing(report, "child run(s) still active at the end")
        self.failing(report, "not their work item's")
        # Before the end, a running child may still act.
        self.assertNotIn(5, [e["run_id"] for e in self.l.check()["wrong_run_effects"]])

    def test_an_answer_to_another_run_is_no_evidence(self):
        self.l.replies[0]["run_id"] = 999
        report = self.l.check(final=True)
        self.failing(report, "sent to the wrong run")
        self.assertIn({"work_id": "a1", "intent": "answer"}, report["missing_replies"])

    def test_a_stale_reply_to_the_wrong_target_or_open_run_is_no_evidence(self):
        self.l.replies[2]["run_id"] = 1
        self.failing(self.l.check(final=True), "sent to the wrong run")
        self.l.replies[2].update(run_id=2, open_run_id=1)
        report = self.l.check(final=True)
        self.failing(report, "sent to the wrong run")
        self.assertIn({"work_id": "s1", "intent": "stale"}, report["missing_replies"])

    def test_a_reply_for_unplanned_work_fails(self):
        self.l.replies.append({"ts": iso(56), "work_id": "zz", "run_id": 2, "intent": "answer", "http_status": 202})
        self.failing(self.l.check(final=True), "unplanned work")

    def test_a_rehearsal_with_no_faults_fails_at_final_unless_none_were_meant(self):
        self.l.faults = []
        self.failing(self.l.check(final=True), "fewer than 1")
        self.assertTrue(self.l.check(final=True, min_faults=0)["ok"])
        self.failing(self.l.check(min_faults=1), "fewer than 1")

    def test_the_scenarios_faults_must_each_have_been_carried_out_in_order(self):
        self.assertTrue(self.l.check(final=True, expect_faults=["restart_core"])["ok"])
        self.failing(self.l.check(final=True, expect_faults=["restart_core", "kill_subagent"]), "differ from the scenario")
        self.l.faults = [{"ts": iso(100), "fault": "restart_core", "fault_id": "f1"}]
        self.failing(self.l.check(expect_faults=["restart_core"]), "differ from the scenario")

    def test_scenario_faults_leave_out_actions(self):
        path = os.path.join(self.tmp, "scenario.json")
        with open(path, "w") as f:
            json.dump([{"sleep": 1}, {"fault": "kill_worker"}, {"fault": "start_worker"}, {"wait_for": {}},
                       {"fault": "kill_subagent", "work_id": "a3"}], f)
        self.assertEqual(reconcile.scenario_faults(path), ["kill_worker", "kill_subagent"])
        with open(os.path.join(HERE, "smoke-faults.json")) as f:
            steps = json.load(f)
        self.assertEqual(reconcile.scenario_faults(os.path.join(HERE, "smoke-faults.json")),
                         [s["fault"] for s in steps if s.get("fault") not in (None, "start_worker")])

    def test_an_approval_with_no_answer_on_record_fails(self):
        self.l.replies = [r for r in self.l.replies if not (r["work_id"] == "a1" and r["intent"] == "answer")]
        self.failing(self.l.check(), "planned reply(ies) with no record")

    def test_missing_duplicate_and_stale_replies_fail(self):
        self.l.replies = [r for r in self.l.replies if r["intent"] == "answer"]
        report = self.l.check(final=True)
        self.assertEqual({(m["work_id"], m["intent"]) for m in report["missing_replies"]}, {("a1", "duplicate"), ("s1", "stale")})

    def test_a_reply_that_never_reached_core_fails(self):
        self.l.replies[1].update(http_status=None, error=":econnrefused")
        self.failing(self.l.check(final=True), "reply outcome")

    def test_planned_work_never_sent_fails(self):
        self.l.plan["items"].append({"work_id": "b1", "kind": "approve", "at": 0, "after": "a1", "deadline_s": 300})
        self.failing(self.l.check(final=True), "not sent by the end")
        # Before the end, only once its deadline has passed.
        self.l.plan["items"][-1]["deadline_s"] = 9_000
        self.assertNotIn("b1", json.dumps(self.l.check()["unsent_work"]))
        self.l.plan["items"][-1]["deadline_s"] = 300
        self.failing(self.l.check(), "not sent by their deadline")

    def test_failed_and_unfinished_faults_fail(self):
        self.l.faults.append({"ts": iso(200), "fault_error": "kill_subagent", "fault_id": "f2", "error": "no process parked"})
        self.failing(self.l.check(), "fault(s) failed")
        self.l.faults = self.l.faults[:2] + [{"ts": iso(300), "fault": "kill_worker", "fault_id": "f3"}]
        self.failing(self.l.check(final=True), "never finished")
        self.l.faults = self.l.faults[:2] + [{"ts": iso(300), "fault": "kill_worker"}, {"ts": iso(301), "fault_done": "kill_worker"}]
        self.failing(self.l.check(), "never finished")

    def test_rows_after_the_snapshot_do_not_change_its_verdict(self):
        before = self.l.check(final=True)
        self.l.effects.append({"ts": iso(700), "work_id": "e1", "run_id": 1, "idempotency_key": "k1"})
        self.l.faults += [{"ts": iso(650), "fault": "kill_worker", "fault_id": "f9"},
                          {"ts": iso(651), "fault_error": "kill_worker", "fault_id": "f9", "error": "x"}]
        self.l.beats.append({"ts": iso(601), "source": "steward"})
        self.l.replies.append({"ts": iso(640), "work_id": "a1", "run_id": 2, "intent": "duplicate", "http_status": 202})
        after = self.l.check(final=True)
        self.assertTrue(after["ok"], after["failures"])
        self.assertEqual({k: v for k, v in before.items()}, after)

    def test_until_bounds_the_evidence_and_recovery(self):
        self.l.beats = [b for b in self.l.beats if not (b["source"] == "steward" and 100 < int((reconcile.ts(b["ts"]) - T0).total_seconds()) < 300)]
        report = self.l.check(until=T0 + timedelta(seconds=200))
        self.assertEqual(report["recoveries"][0]["recovery_s"], None)
        self.assertEqual(report["window"][1], iso(200))

    def test_an_incomplete_snapshot_fails(self):
        self.l.snapshot["complete"] = False
        self.failing(self.l.check(final=True), "snapshot incomplete")
        del self.l.snapshot["complete"]
        self.failing(self.l.check(final=True), "snapshot incomplete")

    def test_an_expected_run_missing_from_the_snapshot_fails(self):
        self.l.snapshot["data"] = [r for r in self.l.runs if r["id"] != 1]
        self.failing(self.l.check(final=True), "missing from the snapshot")

    def test_heartbeats_are_required_from_the_plans_start_and_one_lost_beat_shows(self):
        self.l.beats = [b for b in self.l.beats if not (b["source"] == "harness" and b["ts"] < iso(300))]
        self.failing(self.l.check(), "missing harness heartbeats")
        self.l = Ledger(self.tmp)
        self.l.beats = [b for b in self.l.beats if not (b["source"] == "steward" and b["ts"] == iso(240))]
        self.failing(self.l.check(), "missing steward heartbeats: 1 gap")

    def test_a_harness_that_stopped_early_fails(self):
        self.l.done["why"] = "quiesce timeout"
        self.failing(self.l.check(final=True), "stopped early")

    def test_cli_exit_codes(self):
        self.l.write()
        snap = os.path.join(self.tmp, "snap.json")
        with open(snap, "w") as f:
            json.dump(self.l.snapshot, f)
        with redirect_stdout(io.StringIO()):
            self.assertEqual(reconcile.main(["r", self.tmp, snap, "--heartbeat-every", "60", "--final"]), 0)
            self.l.snapshot["complete"] = False
            with open(snap, "w") as f:
                json.dump(self.l.snapshot, f)
            self.assertEqual(reconcile.main(["r", self.tmp, snap, "--final"]), 1)
        with open(snap, "w") as f:
            json.dump([], f)
        with redirect_stderr(io.StringIO()):
            self.assertEqual(reconcile.main(["r", self.tmp, snap]), 2)
            self.assertEqual(reconcile.main(["r", self.tmp]), 2)


class FaultsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        faults.ARGS = types.SimpleNamespace(ledger=self.tmp, project="p", file=["a.yml"])
        self.calls = []
        self.real_rpc = faults.rpc
        faults.rpc = self.fake_rpc
        self.answer = {"found": 1, "targets": 1, "killed": 1, "dead": 1, "states": ["waiting:7"]}

    def tearDown(self):
        faults.rpc = self.real_rpc
        shutil.rmtree(self.tmp)

    def fake_rpc(self, expr):
        self.calls.append(expr)
        if isinstance(self.answer, Exception):
            raise self.answer
        return json.dumps(self.answer) if isinstance(self.answer, dict) else self.answer

    def observe(self, *rows):
        with open(os.path.join(self.tmp, "observations.jsonl"), "a") as f:
            for r in rows:
                f.write(json.dumps(r) + "\n")

    def test_core_back_is_judged_by_position_not_by_a_lagging_clock(self):
        # The harness's clock (the Docker VM's) runs 10 minutes behind the
        # host's, as after the host sleeps; its api_up still counts.
        self.observe({"ts": "2000-01-01T00:00:00Z", "event": "api_up"})
        real_compose, real_sleep = faults.compose, faults.time.sleep

        def compose(*args):
            if args[:1] == ("start",):
                self.observe({"ts": "2000-01-01T00:00:05Z", "event": "api_down"},
                             {"ts": "2000-01-01T00:00:07Z", "event": "api_up"})
            return ""

        faults.compose, faults.time.sleep = compose, lambda s: None
        try:
            self.quiet(faults.act, "restart_core", "2099-01-01T00:00:00Z")
            # An api_up from before the kill is not taken for core coming back.
            faults.compose = lambda *args: ""
            with self.assertRaises(TimeoutError):
                self.quiet(faults.act, "restart_core", "2099-01-01T00:00:00Z", api_timeout_s=1)
        finally:
            faults.compose, faults.time.sleep = real_compose, real_sleep

    def entries(self):
        with open(os.path.join(self.tmp, "faults.jsonl")) as f:
            return [json.loads(line) for line in f]

    def quiet(self, fn, *args, **kw):
        with redirect_stdout(io.StringIO()):
            return fn(*args, **kw)

    def test_the_target_is_the_waits_actual_conversation_and_run(self):
        self.observe({"ts": iso(1), "event": "waiting", "work_id": "s1", "run_id": 7, "conversation": "pair-1"})
        result = self.quiet(faults.fault, "kill_subagent", work_id="s1")
        self.assertIn('conversation = "pair-1"; run_id = 7; kill? = true', self.calls[0])
        self.assertEqual(result["conversation"], "pair-1")
        done = [e for e in self.entries() if "fault_done" in e]
        self.assertEqual(len(done), 1)
        self.assertEqual(done[0]["fault_id"], self.entries()[0]["fault_id"])

    def test_a_wait_that_has_ended_is_not_a_target(self):
        self.observe({"ts": iso(1), "event": "waiting", "work_id": "a1", "run_id": 7, "conversation": "a1"},
                     {"ts": iso(2), "event": "terminal", "work_id": "a1", "run_id": 7, "status": "completed"})
        self.assertEqual(faults.open_waits(), [])
        with self.assertRaises(faults.FaultError):
            self.quiet(faults.fault, "kill_subagent", work_id="a1")
        self.assertEqual(self.calls, [])
        kinds = [next(k for k in ("fault", "fault_done", "fault_error") if k in e) for e in self.entries()]
        self.assertEqual(kinds, ["fault", "fault_error"])

    def test_an_empty_selection_is_a_failed_fault(self):
        self.answer = {"found": 0, "targets": 0, "killed": 0, "dead": 0, "states": []}
        with self.assertRaises(faults.FaultError):
            self.quiet(faults.fault, "kill_subagent", conversation="x", run_id=3)
        self.assertFalse(any("fault_done" in e for e in self.entries()))
        self.assertIn("no process parked", self.entries()[-1]["error"])

    def test_a_kill_that_is_not_confirmed_is_a_failed_fault(self):
        self.answer = {"found": 1, "targets": 1, "killed": 1, "dead": 0, "states": ["waiting:3"]}
        with self.assertRaises(faults.FaultError):
            self.quiet(faults.fault, "kill_subagent", conversation="x", run_id=3)
        self.assertIn("confirmed dead", self.entries()[-1]["error"])

    def test_an_rpc_error_or_garbage_is_a_failed_fault(self):
        self.answer = RuntimeError("exec app: no such service")
        with self.assertRaises(RuntimeError):
            self.quiet(faults.fault, "kill_subagent", conversation="x", run_id=3)
        self.answer = "Protocol 'inet_tcp': register/listen error"
        with self.assertRaises(faults.FaultError):
            self.quiet(faults.fault, "kill_subagent", conversation="x", run_id=3)
        self.assertEqual(sum("fault_error" in e for e in self.entries()), 2)

    def test_a_failed_scenario_step_exits_non_zero(self):
        scenario = os.path.join(self.tmp, "s.json")
        with open(scenario, "w") as f:
            json.dump([{"fault": "kill_subagent", "work_id": "nope"}], f)
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as e:
                faults.main(["--ledger", self.tmp, "--project", "p", "-f", "a.yml", "--scenario", scenario])
        self.assertEqual(e.exception.code, 1)
        faults.rpc = self.fake_rpc  # main() reset ARGS only


STUB_DOCKER = """#!/bin/sh
echo "$*" >> "$STUB_LOG"
case "$1" in
  inspect) echo "${STUB_STATE:-exited 0}"; exit 0 ;;
esac
case "$1 $2" in
  "volume ls") [ -n "${STUB_IN_USE:-}" ] && echo vol1; exit 0 ;;
esac
case "$*" in
  *" ps -a -q harness"*) echo cid ;;
  *" ps -a -q") [ -n "${STUB_IN_USE:-}" ] && echo c1 ;;
  *" up -d app worker harness"*)
    if [ "${STUB_HARNESS:-finish}" = finish ]; then
      echo '{}' > "$LEDGER_DIR/done.json"; echo '{}' > "$LEDGER_DIR/runs-final.json"
    fi ;;
  *" run "*) [ "${STUB_BUILD:-0}" = 0 ] || exit 1 ;;
esac
exit 0
"""


class SmokeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.log = os.path.join(self.tmp, "docker.log")
        stub = os.path.join(self.tmp, "docker")
        with open(stub, "w") as f:
            f.write(STUB_DOCKER)
        os.chmod(stub, 0o755)
        env_file = os.path.join(self.tmp, "env")
        with open(env_file, "w") as f:
            f.write("POSTGRES_USER=u\nPOSTGRES_PASSWORD=p\nSECRET_KEY_BASE=s\n")
        scripts = {"faults": 'exit "${STUB_FAULTS:-0}"\n', "reconcile": 'echo "{}"; exit "${STUB_RECONCILE:-0}"\n'}
        for name, body in scripts.items():
            with open(os.path.join(self.tmp, name), "w") as f:
                f.write("#!/bin/sh\n" + body)
            os.chmod(os.path.join(self.tmp, name), 0o755)
        self.env = {"PATH": os.environ["PATH"], "STUB_LOG": self.log, "SMOKE_DOCKER": stub, "SMOKE_ENV_FILE": env_file,
                    "SMOKE_FAULTS": os.path.join(self.tmp, "faults"), "SMOKE_RECONCILE": os.path.join(self.tmp, "reconcile"),
                    "SMOKE_POLL_S": "1", "SMOKE_WAIT_S": "2"}

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def smoke(self, out=None, **env):
        out = out or os.path.join(self.tmp, "out")
        p = subprocess.run([os.path.join(HERE, "smoke.sh"), out], env={**self.env, **env},
                           capture_output=True, text=True, timeout=60)
        calls = []
        if os.path.exists(self.log):
            with open(self.log) as f:
                calls = f.read().splitlines()
            os.remove(self.log)
        return p, calls

    def assertCleanedUp(self, calls):
        downs = [c for c in calls if " down -v --remove-orphans" in c]
        self.assertEqual(len(downs), 1, calls)
        self.assertRegex(downs[0], r"-p norns-fault-injection-smoke-[0-9a-f]{16} ")

    def test_all_good_exits_zero_and_removes_only_its_own_project(self):
        p, calls = self.smoke()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertCleanedUp(calls)
        self.assertFalse(any("-p norns-fault-injection " in c for c in calls))

    def test_a_project_override_is_ignored(self):
        p, calls = self.smoke(SMOKE_PROJECT="norns-fault-injection")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertCleanedUp(calls)
        self.assertFalse(any("-p norns-fault-injection " in c for c in calls), calls)

    def test_a_project_name_already_in_use_is_left_alone(self):
        p, calls = self.smoke(STUB_IN_USE="1")
        self.assertEqual(p.returncode, 2, p.stderr)
        self.assertIn("already has containers or volumes", p.stderr)
        self.assertFalse(any(" down" in c or " up " in c or " run " in c for c in calls), calls)

    def test_the_final_reconciliation_checks_the_scenarios_faults(self):
        args = os.path.join(self.tmp, "reconcile-args")
        with open(os.path.join(self.tmp, "reconcile"), "w") as f:
            f.write(f'#!/bin/sh\necho "$*" > {args}\necho "{{}}"\n')
        p, _ = self.smoke()
        self.assertEqual(p.returncode, 0, p.stderr)
        with open(args) as f:
            self.assertIn("--final --expect-faults test/rehearsal/smoke-faults.json", f.read())

    def test_a_failed_fault_driver_fails_the_run(self):
        p, calls = self.smoke(STUB_FAULTS="3")
        self.assertEqual(p.returncode, 4, p.stderr)
        self.assertIn("fault driver failed (exit 3)", p.stderr)
        self.assertCleanedUp(calls)

    def test_a_failed_reconciliation_fails_the_run(self):
        p, _ = self.smoke(STUB_RECONCILE="1")
        self.assertEqual(p.returncode, 1)
        p, _ = self.smoke(out=os.path.join(self.tmp, "out2"), STUB_RECONCILE="2")
        self.assertEqual(p.returncode, 2)

    def test_a_reused_output_directory_is_refused_before_anything_runs(self):
        out = os.path.join(self.tmp, "stale")
        os.makedirs(os.path.join(out, "ledger"))
        with open(os.path.join(out, "ledger", "done.json"), "w") as f:
            f.write("{}")
        p, calls = self.smoke(out=out)
        self.assertEqual(p.returncode, 2)
        self.assertIn("not empty", p.stderr)
        self.assertEqual(calls, [])

    def test_a_harness_that_died_fails_without_waiting(self):
        started = time.time()
        p, calls = self.smoke(STUB_HARNESS="die", STUB_STATE="exited 1", SMOKE_WAIT_S="30")
        self.assertEqual(p.returncode, 5, p.stderr)
        self.assertLess(time.time() - started, 15)
        self.assertIn("harness left no done.json", p.stderr)
        self.assertCleanedUp(calls)

    def test_a_harness_that_never_finishes_is_given_up_on(self):
        p, calls = self.smoke(STUB_HARNESS="hang", STUB_STATE="running 0")
        self.assertEqual(p.returncode, 5, p.stderr)
        self.assertIn("still running after 2s", p.stderr)
        self.assertCleanedUp(calls)

    def test_a_failed_build_stops_the_run_and_cleans_up(self):
        p, calls = self.smoke(STUB_BUILD="1")
        self.assertEqual(p.returncode, 3, p.stderr)
        self.assertFalse(any("up -d app worker harness" in c for c in calls))
        self.assertCleanedUp(calls)


if __name__ == "__main__":
    unittest.main(verbosity=1)
