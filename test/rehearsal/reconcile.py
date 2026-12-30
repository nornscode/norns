#!/usr/bin/env python3
"""Reconcile a Norns rehearsal against its external ledger.

The ledger is written by the harness, the synthetic worker and the fault
driver, never by Norns, so a stopped or lying runtime cannot make it look
healthy. See docs/fault-injection.md (Local rehearsal) for what writes
each file.

    reconcile.py LEDGER_DIR SNAPSHOT [--since ISO] [--until ISO]
                 [--heartbeat-every SECONDS] [--grace SECONDS] [--final]
                 [--expect-faults SCENARIO.json] [--min-faults N]

--expect-faults: the faults the scenario carries out (its "fault" steps,
not actions) must each have finished, in that order. --min-faults: at
least N finished faults; 1 by default at --final, so a rehearsal whose
fault driver never ran or never logged cannot pass. --min-faults 0 for a
run without faults.

LEDGER_DIR holds plan.json, done.json and JSON-lines files, one object per
line, each with "ts" (ISO 8601, UTC):

  plan.json        harness, before any work: started_at, every planned item
  expected.jsonl   harness, before it sends an item: work_id, kind,
                   expect_effects, deadline; then a line binding work_id to
                   run_id once the run exists (lines merge by work_id)
  effects.jsonl    worker, after each tool call: work_id, tool,
                   idempotency_key, run_id, duplicate (bool)
  heartbeat.jsonl  source ("steward" via its heartbeat tool, "harness")
  faults.jsonl     fault driver: fault / fault_done / fault_error, by fault_id
  replies.jsonl    harness: run_id, intent ("answer" | "duplicate" |
                   "stale"), http_status (null when it never reached core)
  observations.jsonl  harness: api_up / api_down, waiting, terminal
  done.json        harness, when it stops: why, open items

SNAPSHOT is the harness's runs snapshot ({"taken_at", "complete", "data"}).
Its taken_at is "now", and no ledger line at or after it (or after
--until, if earlier) is read, so a report made later from the same
snapshot gives the same verdict.

Prints the report as JSON. Exits 1 when any check fails, 2 when the input
cannot be read. Tests: python3 -I test/rehearsal/test_rehearsal.py
"""

import json
import os
import sys
from collections import Counter
from datetime import datetime, timedelta

ACTIVE = {"pending", "running", "waiting"}
TERMINAL = {"completed", "failed", "cancelled", "superseded"}
WANT_STATUS = {"answer": 202, "duplicate": 409, "stale": 409}
# Steps that restore a component: not faults (faults.py ACTIONS).
ACTIONS = {"start_worker"}
# A fault still running this long after it began is reported unfinished
# (at --final, any unfinished fault is).
FAULT_TIMEOUT_S = 900


def ts(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def read_jsonl(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(line) for line in f if line.strip()]


def read_json(path):
    if not os.path.exists(path):
        return None
    with open(path) as f:
        return json.load(f)


def merge_expected(rows):
    merged = {}
    for row in rows:
        merged.setdefault(row["work_id"], {}).update(row)
    return merged


def outages(observations):
    spans, down = [], None
    for o in observations:
        if o.get("event") == "api_down" and down is None:
            down = ts(o["ts"])
        elif o.get("event") == "api_up" and down is not None:
            spans.append(int((ts(o["ts"]) - down).total_seconds()))
            down = None
    return spans


def recent(run, now, grace):
    """A row that moved within the grace period is still in progress."""
    updated = run.get("updated_at")
    return bool(updated) and (now - ts(updated)).total_seconds() < grace


def reconcile(ledger_dir, snapshot, since=None, until=None, heartbeat_every=300, final=False, grace=120,
              expect_faults=None, min_faults=None):
    failures = []
    fail = failures.append

    if not isinstance(snapshot, dict) or not snapshot.get("taken_at"):
        raise ValueError("snapshot has no taken_at: give the harness's runs-*.json")
    now = ts(snapshot["taken_at"])
    cutoff = min(until, now) if until else now
    runs = snapshot.get("data") or []
    runs_by_id = {r["id"]: r for r in runs}
    if snapshot.get("complete") is not True:
        fail("runs snapshot incomplete: rows may be missing")

    plan = read_json(os.path.join(ledger_dir, "plan.json"))
    if plan is None:
        fail("no plan.json: the harness never started, or this is not its ledger")
        plan = {"started_at": None, "items": []}
    start = ts(plan["started_at"]) if plan.get("started_at") else None
    since = max(since, start) if since and start else (since or start or cutoff)
    planned = {i["work_id"]: i for i in plan.get("items", [])}

    # Evidence is bounded by the cutoff: nothing written at or after the
    # snapshot (or --until) is read. Windowed checks also start at `since`.
    def load(name):
        return [r for r in read_jsonl(os.path.join(ledger_dir, name)) if ts(r["ts"]) < cutoff]

    def windowed(rows):
        return [r for r in rows if ts(r["ts"]) >= since]

    expected = merge_expected(load("expected.jsonl"))
    effects, beats, faults, replies, observations = (load(n) for n in
        ["effects.jsonl", "heartbeat.jsonl", "faults.jsonl", "replies.jsonl", "observations.jsonl"])

    # -- heartbeats: both sources, from the window's start (the plan's
    # start at the latest) to the cutoff. A gap over 1.5 intervals is a
    # lost beat.
    gaps = {}
    for source in ["steward", "harness"]:
        times = sorted(ts(b["ts"]) for b in windowed(beats) if b.get("source") == source)
        edges = [since] + times + [cutoff]
        missing = [(a, b) for a, b in zip(edges, edges[1:]) if (b - a).total_seconds() > 1.5 * heartbeat_every]
        gaps[source] = {
            "beats": len(times),
            "missing_intervals": [[a.isoformat(), b.isoformat(), int((b - a).total_seconds())] for a, b in missing],
        }
        if missing:
            fail(f"missing {source} heartbeats: {len(missing)} gap(s)")

    # -- faults: each must finish; a failed one fails the run. Recovery is
    # from the fault to the first steward beat after it, before the cutoff.
    in_window = windowed(faults)
    started = {f["fault_id"]: f for f in in_window if "fault" in f and f.get("fault_id")}
    done = {f.get("fault_id") for f in faults if "fault_done" in f}
    errors = [f for f in in_window if "fault_error" in f]
    errored = {f.get("fault_id") for f in errors}
    unfinished = [f for fid, f in started.items() if fid not in done and fid not in errored
                  and (final or (cutoff - ts(f["ts"])).total_seconds() > FAULT_TIMEOUT_S)]
    unfinished += [f for f in in_window if "fault" in f and not f.get("fault_id")]
    if errors:
        fail(f"{len(errors)} fault(s) failed")
    if unfinished:
        fail(f"{len(unfinished)} fault(s) never finished")

    # Fault evidence: a rehearsal's faults must be on record as carried
    # out, so a driver that never ran (or a lost faults.jsonl) cannot pass.
    completed = [f["fault"] for f in sorted(started.values(), key=lambda f: f["ts"]) if f["fault_id"] in done]
    if min_faults is None:
        min_faults = 1 if final else 0
    if len(completed) < min_faults:
        fail(f"{len(completed)} fault(s) carried out, fewer than {min_faults}")
    if expect_faults is not None and completed != expect_faults:
        fail(f"faults carried out {completed} differ from the scenario's {expect_faults}")

    steward = sorted(ts(b["ts"]) for b in beats if b.get("source") == "steward")
    recoveries = []
    for f in sorted(started.values(), key=lambda f: f["ts"]):
        t = ts(f["ts"])
        after = next((b for b in steward if b > t), None)
        recoveries.append({"fault": f["fault"], "ts": f["ts"], "recovery_s": after and int((after - t).total_seconds())})
        if after is None and (cutoff - t).total_seconds() > 2 * heartbeat_every:
            fail(f"no recovery after {f['fault']} at {f['ts']}")
    measured = [r["recovery_s"] for r in recoveries if r["recovery_s"] is not None]

    # -- effects: each from a planned item, once per key, and keyed. A
    # direct item acts in its own run; a delegation only in a child of its
    # run (at --final, a completed one).
    def runs_for(work_id):
        run_id = expected.get(work_id, {}).get("run_id")
        if run_id is None:
            return set()
        if planned[work_id].get("kind") != "delegate":
            return {run_id}
        return {r["id"] for r in runs if r.get("parent_run_id") == run_id
                and (not final or r["status"] == "completed")}

    acted = [e for e in effects if not e.get("duplicate")]
    unexpected = [e for e in acted if e.get("work_id") not in planned]
    wrong_run = [e for e in acted if e.get("work_id") in planned and e.get("run_id") not in runs_for(e["work_id"])]
    per_key = Counter(e["idempotency_key"] for e in acted if e.get("idempotency_key"))
    duplicates = {k: n for k, n in per_key.items() if n > 1}
    unkeyed = [e for e in acted if not e.get("idempotency_key")]
    if unexpected:
        fail(f"{len(unexpected)} effect(s) for work that was never planned")
    if wrong_run:
        fail(f"{len(wrong_run)} effect(s) by a run that is not their work item's")
    if duplicates:
        fail(f"duplicate effects under {len(duplicates)} key(s)")
    if unkeyed:
        fail(f"{len(unkeyed)} effect(s) delivered without an idempotency key")

    # -- planned work: sent and bound to a run; its effects arrive by its
    # deadline, once its run has ended, or (at --final) at all.
    good = Counter(e["work_id"] for e in acted if e.get("work_id") in planned and e not in wrong_run)
    unsent, missing_work, extra_work, failed_work, unreconciled, absent_runs = [], [], [], [], [], []
    for work_id, item in planned.items():
        exp = expected.get(work_id)
        if not exp or exp.get("run_id") is None:
            due_at = start + timedelta(seconds=item.get("at", 0) + item.get("deadline_s", 0)) if start else None
            if final or (due_at and due_at < now):
                unsent.append({"work_id": work_id, "logged": bool(exp)})
            continue
        run = runs_by_id.get(exp["run_id"])
        if run is None:
            absent_runs.append({"work_id": work_id, "run_id": exp["run_id"]})
        ended = run is not None and run["status"] in TERMINAL
        n, want = good.get(work_id, 0), item.get("expect_effects", 1)
        due = final or ended or ("deadline" in exp and ts(exp["deadline"]) < now)
        if n > want:
            extra_work.append({"work_id": work_id, "expected": want, "observed": n})
        elif n < want and due:
            missing_work.append({"work_id": work_id, "expected": want, "observed": n, "status": run and run["status"]})
        if run is not None and run["status"] in ("failed", "cancelled"):
            failed_work.append({"work_id": work_id, "run_id": run["id"], "status": run["status"],
                                "error": (run.get("failure_metadata") or {}).get("error")})
        if final and not ended:
            unreconciled.append({"work_id": work_id, "run_id": exp["run_id"], "status": run and run["status"]})
    if unsent:
        fail(f"{len(unsent)} planned item(s) not sent" + (" by the end" if final else " by their deadline"))
    if absent_runs:
        fail(f"{len(absent_runs)} expected run(s) missing from the snapshot")
    if missing_work:
        fail(f"{len(missing_work)} expected work item(s) missing effects")
    if extra_work:
        fail(f"{len(extra_work)} work item(s) with more effects than expected")
    if failed_work:
        fail(f"{len(failed_work)} expected run(s) failed")
    if unreconciled:
        fail(f"{len(unreconciled)} expected run(s) not terminal at the end")

    # A child of an expected run that is still active at the end was left
    # behind by its parent.
    bound = {e["run_id"] for e in expected.values() if e.get("run_id") is not None}
    stranded = [{"run_id": r["id"], "parent_run_id": r["parent_run_id"], "status": r["status"]}
                for r in runs if final and r.get("parent_run_id") in bound and r["status"] not in TERMINAL]
    if stranded:
        fail(f"{len(stranded)} child run(s) still active at the end")

    # -- replies: each has the contract's outcome (one that never reached
    # core has none), and every planned reply is on record once its run
    # has ended: an answer for each approval, and its duplicate and stale.
    reply_violations = [r for r in replies if r.get("http_status") != WANT_STATUS.get(r.get("intent"))]
    if reply_violations:
        fail(f"{len(reply_violations)} reply outcome(s) differ from the contract")
    # A reply counts only when it went to the right run: an answer or
    # duplicate to the item's own run, a stale reply to its target's run
    # while the item's run was the one open.
    def run_of(work_id):
        return expected.get(work_id, {}).get("run_id")

    def well_aimed(r):
        item = planned.get(r.get("work_id"), {})
        if r.get("intent") == "stale":
            return r.get("run_id") == run_of(item.get("stale_to")) and r.get("open_run_id") == run_of(r["work_id"])
        return r.get("run_id") == run_of(r.get("work_id"))

    misdirected = [r for r in replies if r.get("work_id") in planned and not well_aimed(r)]
    unplanned_replies = [r for r in replies if r.get("work_id") not in planned]
    if misdirected or unplanned_replies:
        fail(f"{len(misdirected) + len(unplanned_replies)} reply(ies) sent to the wrong run or for unplanned work")
    on_record = {(r.get("work_id"), r.get("intent")) for r in replies if r.get("work_id") in planned and well_aimed(r)}
    missing_replies = []
    for work_id, item in planned.items():
        if item.get("kind") != "approve":
            continue
        run = runs_by_id.get(expected.get(work_id, {}).get("run_id"))
        if not (final or (run is not None and run["status"] in TERMINAL)):
            continue
        wanted = ["answer"] + (["duplicate"] if item.get("duplicate") else []) + (["stale"] if item.get("stale_to") else [])
        missing_replies += [{"work_id": work_id, "intent": i} for i in wanted if (work_id, i) not in on_record]
    if missing_replies:
        fail(f"{len(missing_replies)} planned reply(ies) with no record")

    # -- waits and active rows. An active row is explained by expected work
    # (or its child) before its deadline, or by having moved just now.
    answered = {(r["run_id"], r.get("tool_call_id")) for r in replies if r.get("intent") == "answer"}
    deadline_of = {e["run_id"]: ts(e["deadline"]) for e in expected.values() if e.get("run_id") and e.get("deadline")}
    unanswered, unexplained = [], []
    for run in runs:
        if run["status"] not in ACTIVE:
            continue
        question = (run.get("waiting_for") or {}).get("tool_call_id")
        deadline = deadline_of.get(run["id"]) or deadline_of.get(run.get("parent_run_id"))
        if run["status"] == "waiting" and ((run["id"], question) in answered or (deadline and deadline < now)):
            unanswered.append({"run_id": run["id"], "question": question})
        elif recent(run, now, grace) or (deadline is not None and (final or deadline >= now)):
            continue  # in progress, or reported as unreconciled at --final
        else:
            unexplained.append({"run_id": run["id"], "status": run["status"], "updated_at": run.get("updated_at")})
    if unanswered:
        fail(f"{len(unanswered)} unanswered wait(s)")
    if unexplained:
        fail(f"{len(unexplained)} unexplained active row(s)")

    # -- the harness itself finished its work, before the snapshot.
    finished = read_json(os.path.join(ledger_dir, "done.json"))
    if final:
        if finished is None or ts(finished["ts"]) >= cutoff:
            fail("the harness had not finished when the snapshot was taken")
        elif finished.get("why") != "all work finished":
            fail(f"the harness stopped early: {finished.get('why')}")

    return {
        "window": [since.isoformat(), cutoff.isoformat()],
        "heartbeats": gaps,
        "faults": len(started),
        "fault_errors": errors,
        "unfinished_faults": unfinished,
        "longest_recovery_s": max(measured) if measured else None,
        "api_outages_s": outages(windowed(observations)),
        "recoveries": recoveries,
        "duplicate_effects": duplicates,
        "unkeyed_effects": len(unkeyed),
        "unexpected_effects": unexpected,
        "wrong_run_effects": wrong_run,
        "unsent_work": unsent,
        "missing_work": missing_work,
        "extra_work": extra_work,
        "failed_work": failed_work,
        "absent_runs": absent_runs,
        "reply_violations": reply_violations,
        "missing_replies": missing_replies,
        "unanswered_waits": unanswered,
        "unexplained_active_rows": unexplained,
        "unreconciled": unreconciled,
        "stranded_children": stranded,
        "misdirected_replies": misdirected + unplanned_replies,
        "faults_carried_out": completed,
        "ok": not failures,
        "failures": failures,
    }


def scenario_faults(path):
    with open(path) as f:
        return [s["fault"] for s in json.load(f) if "fault" in s and s["fault"] not in ACTIONS]


def main(argv):
    args, opts = [], {}
    it = iter(argv[1:])
    try:
        for a in it:
            if a == "--final":
                opts["final"] = True
            elif a.startswith("--"):
                opts[a[2:].replace("-", "_")] = next(it)
            else:
                args.append(a)
        ledger_dir, snapshot_path = args
        with open(snapshot_path) as f:
            snapshot = json.load(f)
        report = reconcile(
            ledger_dir,
            snapshot,
            since=opts.get("since") and ts(opts["since"]),
            until=opts.get("until") and ts(opts["until"]),
            heartbeat_every=int(opts.get("heartbeat_every", 300)),
            final=opts.get("final", False),
            grace=int(opts.get("grace", 120)),
            expect_faults=opts.get("expect_faults") and scenario_faults(opts["expect_faults"]),
            min_faults=int(opts["min_faults"]) if "min_faults" in opts else None,
        )
    except (ValueError, OSError, StopIteration, KeyError) as e:
        print(f"reconcile: {type(e).__name__}: {e}", file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
