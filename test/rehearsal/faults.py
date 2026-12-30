#!/usr/bin/env python3
"""Fault driver for the local rehearsal. Runs on the host and acts on the
disposable compose stack only (the project and files it is given).

Every fault is written to LEDGER/faults.jsonl *before* it is carried out
({"fault", "fault_id"}), and its end afterwards ({"fault_done",
"fault_id"}), so the reconciliation can measure recovery from the moment
of the fault. A fault that fails is logged as {"fault_error", "fault_id",
"error"}; reconcile.py fails a run with any failed or unfinished fault. In
a scenario the driver then exits 1; in --random it goes on.

    faults.py --ledger DIR --project P -f base.yml -f override.yml \\
              --scenario steps.json            # a fixed sequence (the smoke run)
    faults.py ... --random --seed 1 --hours 72 --per-hour 3   # the long run

Faults:
  kill_worker            SIGKILL the worker container (it reconnects when started)
  start_worker / stop_worker
  restart_core           SIGKILL core, start it, wait for the harness to see the API
  core_first_worker_last SIGKILL worker and core, start core, wait, then the worker
  kill_subagent          kill the subagent parked on one run, node up. Its
                         target is the newest wait the harness observed for
                         a work item (scenario: "work_id"), or a random open
                         wait (--random), and must still be parked on that
                         run: test/rehearsal/kill_subagent.exs checks, kills
                         and confirms. No such process is a failed fault.

Scenario steps: {"fault": name, ...}, {"sleep": s},
{"wait_for": {"file": "effects.jsonl", "where": {...}}, "timeout": s},
{"inspect": "<Elixir expression>", "label": ...}: evaluated on the core
node (read-only, by convention) and logged to faults.jsonl.
"""

import argparse
import json
import os
import random
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone

ARGS = None
HERE = os.path.dirname(os.path.abspath(__file__))


class FaultError(Exception):
    pass


def now():
    return datetime.now(timezone.utc).isoformat()


def log(entry):
    entry = {"ts": now(), **entry}
    with open(os.path.join(ARGS.ledger, "faults.jsonl"), "a") as f:
        f.write(json.dumps(entry) + "\n")
        f.flush()
        os.fsync(f.fileno())
    print(f"{entry['ts']} [faults] {json.dumps(entry)}", flush=True)


def compose(*args, check=True):
    cmd = ["docker", "compose", "-p", ARGS.project]
    for f in ARGS.file:
        cmd += ["-f", f]
    out = subprocess.run(cmd + list(args), capture_output=True, text=True)
    if check and out.returncode != 0:
        raise RuntimeError(f"{' '.join(args)}: {out.stderr.strip()}")
    return out.stdout.strip()


def read_jsonl(name):
    path = os.path.join(ARGS.ledger, name)
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(line) for line in f if line.strip()]


def wait_for(file, where, timeout, skip=0):
    """The first row of `file` past its first `skip` rows that matches."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        for row in read_jsonl(file)[skip:]:
            if all(row.get(k) == v for k, v in where.items()):
                return row
        time.sleep(1)
    raise TimeoutError(f"no {where} in {file} within {timeout}s")


def rows_now(file):
    return len(read_jsonl(file))


def api_back(skip, timeout=300):
    """An api_up the harness wrote after the first `skip` observations.
    Counted by position, not timestamp: the harness stamps rows with the
    Docker VM's clock, which can lag the host's after the host sleeps."""
    return wait_for("observations.jsonl", {"event": "api_up"}, timeout, skip=skip)


def rpc(expr):
    """Evaluate `expr` on the running core node (it runs as norns@host)."""
    host = compose("exec", "-T", "app", "hostname", "-s")
    return compose("exec", "-T", "app", "elixir", "--sname", f"chaos{random.randint(0, 10**6)}",
                   "--cookie", os.environ["REHEARSAL_COOKIE"], "--rpc-eval", f"norns@{host}", expr)


def open_waits():
    """Waits the harness saw that have not ended since: the newest waiting
    observation per run, with no terminal observation for that run after
    it. Each carries the run's actual conversation key."""
    latest, ended = {}, {}
    for o in read_jsonl("observations.jsonl"):
        if o.get("event") == "waiting" and o.get("run_id") is not None:
            latest[o["run_id"]] = o
        elif o.get("event") == "terminal" and o.get("run_id") is not None:
            ended[o["run_id"]] = o["ts"]
    return [o for run, o in latest.items() if run not in ended or ended[run] < o["ts"]]


def wait_target(work_id):
    """The open wait for a work item: its run and conversation."""
    waits = [o for o in open_waits() if o.get("work_id") == work_id]
    if not waits:
        raise FaultError(f"no open wait observed for {work_id}")
    w = waits[-1]
    if not w.get("conversation"):
        raise FaultError(f"wait for {work_id} has no conversation key")
    return w["conversation"], w["run_id"]


def kill_script(conversation, run_id, kill):
    with open(os.path.join(HERE, "kill_subagent.exs")) as f:
        body = f.read()
    prefix = f"conversation = {json.dumps(conversation)}; run_id = {int(run_id)}; kill? = {'true' if kill else 'false'}\n"
    out = rpc(prefix + body)
    try:
        return json.loads(out.strip().splitlines()[-1])
    except (IndexError, ValueError):
        raise FaultError(f"kill_subagent: unreadable answer from core: {out[-200:]!r}")


def target_live(conversation, run_id):
    """Read-only: is a process parked on this run now?"""
    return kill_script(conversation, run_id, False).get("targets", 0) >= 1


# Restoring a component is an action, not a fault: recovery is measured
# from faults only.
ACTIONS = {"start_worker"}


def fault(name, **opts):
    """Log the fault, carry it out, log its end. A failure is logged as
    fault_error with the same id and raised."""
    fault_id = uuid.uuid4().hex[:12]
    started = now()
    log({"action" if name in ACTIONS else "fault": name, "fault_id": fault_id, **opts})
    try:
        result = act(name, started, **opts)
    except Exception as e:
        log({"fault_error": name, "fault_id": fault_id, "error": f"{type(e).__name__}: {e}"})
        raise
    log({"fault_done": name, "fault_id": fault_id, "started": started, **({"result": result} if result else {})})
    return result


def act(name, started, **opts):
    if name == "kill_worker":
        compose("kill", "-s", "KILL", "worker")
    elif name == "stop_worker":
        compose("kill", "-s", "KILL", "worker")
    elif name == "start_worker":
        compose("start", "worker")
    elif name == "restart_core":
        seen = rows_now("observations.jsonl")
        compose("kill", "-s", "KILL", "app")
        time.sleep(opts.get("down_s", 3))
        compose("start", "app")
        api_back(seen, opts.get("api_timeout_s", 300))
    elif name == "core_first_worker_last":
        compose("kill", "-s", "KILL", "worker")
        seen = rows_now("observations.jsonl")
        compose("kill", "-s", "KILL", "app")
        time.sleep(opts.get("down_s", 3))
        compose("start", "app")
        api_back(seen, opts.get("api_timeout_s", 300))
        time.sleep(opts.get("worker_down_s", 30))
        compose("start", "worker")
    elif name == "kill_subagent":
        if "work_id" in opts:
            opts["conversation"], opts["run_id"] = wait_target(opts["work_id"])
        result = kill_script(opts["conversation"], opts["run_id"], True)
        result = {"conversation": opts["conversation"], "run_id": opts["run_id"], **result}
        if result.get("targets", 0) < 1:
            raise FaultError(f"no process parked on run {opts['run_id']} in {opts['conversation']!r}: {result}")
        if result.get("dead") != result.get("targets"):
            raise FaultError(f"killed {result.get('targets')} process(es), {result.get('dead')} confirmed dead: {result}")
        return result
    else:
        raise ValueError(name)
    return None


def run_scenario(path):
    with open(path) as f:
        steps = json.load(f)
    for step in steps:
        if "sleep" in step:
            time.sleep(step["sleep"])
        elif "inspect" in step:
            # Read-only look at core's memory, logged beside the faults.
            try:
                out = rpc(step["inspect"])
            except RuntimeError as e:
                out = f"error: {e}"
            log({"inspect": step.get("label", step["inspect"]), "result": out})
        elif "wait_for" in step:
            wait_for(step["wait_for"]["file"], step["wait_for"]["where"], step.get("timeout", 600))
        else:
            step = dict(step)
            fault(step.pop("fault"), **step)


def run_random(seed, hours, per_hour):
    """Seeded faults for the long run. Stops an hour before the end so the
    last work can finish; the harness's quiesce does the rest."""
    rng = random.Random(seed)
    weights = {"kill_worker": 4, "restart_core": 3, "core_first_worker_last": 2, "kill_subagent": 1}
    names = [n for n, w in weights.items() for _ in range(w)]
    end = time.time() + (hours - 1) * 3600
    while time.time() < end:
        time.sleep(rng.expovariate(per_hour / 3600))
        name = rng.choice(names)
        try:
            if name == "kill_worker":
                fault("kill_worker")
                time.sleep(rng.choice([5, 30, 120]))
                fault("start_worker")
            elif name == "kill_subagent":
                # Only a wait still parked now is a target; with none, no
                # fault is logged (not a failure: there was nothing to kill).
                try:
                    live = [w for w in open_waits() if w.get("conversation") and target_live(w["conversation"], w["run_id"])]
                except Exception as e:
                    log({"fault_error": name, "fault_id": uuid.uuid4().hex[:12], "error": f"choosing a target: {type(e).__name__}: {e}"})
                    continue
                if live:
                    w = rng.choice(live)
                    fault("kill_subagent", conversation=w["conversation"], run_id=w["run_id"])
                else:
                    log({"fault_skipped": name, "reason": "no subagent parked"})
            else:
                fault(name)
        except Exception:  # logged by fault() as fault_error; reconcile fails the run, the driver goes on
            pass


def main(argv=None):
    global ARGS
    p = argparse.ArgumentParser()
    p.add_argument("--ledger", required=True)
    p.add_argument("--project", required=True)
    p.add_argument("-f", "--file", action="append", required=True)
    p.add_argument("--scenario")
    p.add_argument("--random", action="store_true")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--hours", type=float, default=72)
    p.add_argument("--per-hour", type=float, default=3)
    ARGS = p.parse_args(argv)
    if ARGS.scenario:
        try:
            run_scenario(ARGS.scenario)
        except Exception as e:
            print(f"{now()} [faults] scenario failed: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
            sys.exit(1)
    elif ARGS.random:
        run_random(ARGS.seed, ARGS.hours, ARGS.per_hour)
    else:
        sys.exit("give --scenario or --random")


if __name__ == "__main__":
    main()
