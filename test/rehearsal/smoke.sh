#!/bin/sh
# Smoke run of the rehearsal: about ten minutes on a disposable local
# stack, with a real core restart, a worker kill and reconnect, core first
# with the worker last, and one subagent killed with the node up.
#
#   test/rehearsal/smoke.sh OUT_DIR
#
# OUT_DIR must be new or empty: a ledger from an earlier run is never
# reused. Each run gets its own compose project,
# norns-fault-injection-smoke-<random>, which cannot be overridden; if
# that name already has containers or volumes the run stops before
# touching anything. On exit, however it exits, that project's containers
# and volumes are removed and the stack's logs are kept in OUT_DIR.
# Nothing outside the project is touched. Needs .env (throwaway POSTGRES_* and SECRET_KEY_BASE), Docker,
# python3.
#
# Exit status: 0 when the fault driver, the harness and the final
# reconciliation all succeed. Otherwise the first failure: 2 bad
# arguments, a reused OUT_DIR or a project name in use, 3 the build, 4 the fault driver, 5 the
# harness (exited non-zero, left no ledger, or ran past the time limit),
# then the reconciliation's own status (1 a check failed, 2 unreadable).
#
# For tests, without a stack: SMOKE_DOCKER, SMOKE_FAULTS, SMOKE_RECONCILE
# replace the commands; SMOKE_ENV_FILE the .env; SMOKE_WAIT_S and
# SMOKE_POLL_S the harness's time limit and poll interval.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

note() { echo "smoke: $*" >&2; }

OUT=${1:-}
if [ -z "$OUT" ]; then
  note "usage: $0 OUT_DIR (a new or empty directory)"
  exit 2
fi
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
  note "$OUT is not empty: give each run a new directory"
  exit 2
fi
mkdir -p "$OUT/ledger" "$OUT/state"
OUT=$(cd "$OUT" && pwd)

DOCKER=${SMOKE_DOCKER:-docker}
FAULTS=${SMOKE_FAULTS:-python3 test/rehearsal/faults.py}
RECONCILE=${SMOKE_RECONCILE:-python3 -I test/rehearsal/reconcile.py}
POLL_S=${SMOKE_POLL_S:-5}

set -a
. "${SMOKE_ENV_FILE:-./.env}"
REHEARSAL_DIR=$ROOT/test/rehearsal
LEDGER_DIR=$OUT/ledger
STATE_DIR=$OUT/state
REHEARSAL_KEY=nrs_rehearsal_$(openssl rand -hex 16)
REHEARSAL_COOKIE=$(openssl rand -hex 16)
HARNESS_SCENARIO=/rehearsal/smoke.json
DURATION_S=${DURATION_S:-360}
QUIESCE_S=${QUIESCE_S:-180}
set +a

# Generated only: an overridable name could point the cleanup's `down -v`
# at someone else's stack.
PROJECT=norns-fault-injection-smoke-$(openssl rand -hex 8)
WAIT_S=${SMOKE_WAIT_S:-$((DURATION_S + QUIESCE_S + 600))}
FILES="-f docker-compose.yml -f test/rehearsal/compose.rehearsal.yml"
dc() { $DOCKER compose -p "$PROJECT" $FILES "$@"; }

# The name must be unused before the cleanup is armed.
if [ -n "$(dc ps -a -q 2>/dev/null)" ] || \
   [ -n "$($DOCKER volume ls -q --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null)" ]; then
  note "compose project $PROJECT already has containers or volumes: not touching it"
  exit 2
fi

cleanup() {
  dc logs --no-color app worker harness > "$OUT/stack.log" 2>&1 || true
  dc down -v --remove-orphans > /dev/null 2>&1 || note "could not remove compose project $PROJECT"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

echo "out: $OUT; project: $PROJECT"

# A fresh database and a prod build of core, before anything is timed.
# MIX_ENV=prod: ecto.drop asks for confirmation unless --force.
dc up -d db
if ! dc run --rm --no-deps -T app sh -c 'mix deps.get >/dev/null && mix ecto.drop --force --force-drop && mix ecto.create && mix compile' > "$OUT/build.log" 2>&1; then
  note "build failed: see $OUT/build.log"
  exit 3
fi
dc up -d app worker harness

driver=0
$FAULTS --ledger "$LEDGER_DIR" --project "$PROJECT" $FILES \
  --scenario test/rehearsal/smoke-faults.json > "$OUT/faults.log" 2>&1 || driver=$?
[ "$driver" -eq 0 ] || note "fault driver failed (exit $driver): see $OUT/faults.log"

# The harness exits once it has written done.json and the final snapshot.
# Wait for that, but not past the time limit, and not for a harness that
# has already died.
harness=""
waited=0
while :; do
  cid=$(dc ps -a -q harness 2>/dev/null || true)
  state=$($DOCKER inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$cid" 2>/dev/null || echo "missing -")
  case "$state" in
    exited*|dead*|missing*) harness=${state#* }; break ;;
  esac
  if [ "$waited" -ge "$WAIT_S" ]; then
    note "harness still running after ${WAIT_S}s"
    harness=timeout
    break
  fi
  sleep "$POLL_S"
  waited=$((waited + POLL_S))
done

harness_ok=1
[ "$harness" = 0 ] || { note "harness did not finish cleanly ($harness)"; harness_ok=0; }
for f in done.json runs-final.json; do
  [ -f "$LEDGER_DIR/$f" ] || { note "harness left no $f"; harness_ok=0; }
done

reconcile=2
if [ -f "$LEDGER_DIR/runs-final.json" ]; then
  reconcile=0
  $RECONCILE "$LEDGER_DIR" "$LEDGER_DIR/runs-final.json" --heartbeat-every 60 --final \
    --expect-faults test/rehearsal/smoke-faults.json > "$OUT/report.json" || reconcile=$?
fi

echo "driver exit: $driver; harness: $harness; reconcile exit: $reconcile; files in $OUT"
[ "$driver" -eq 0 ] || exit 4
[ "$harness_ok" -eq 1 ] || exit 5
exit "$reconcile"
