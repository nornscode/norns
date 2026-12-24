"""Times the published quickstart, word for word, on a clean machine.

Reads the ```bash blocks between `<!-- quickstart:start -->` and
`<!-- quickstart:end -->` in a Markdown file. The first block runs in one
shell and must end with a worker that stays running; once the worker says it
is ready, the second block runs in another shell, as a person would in a
second terminal. The quickstart passes when the dev server holds a completed
run with a reply.

The one line not run as written is `export ANTHROPIC_API_KEY=...`: the key
comes from this process's environment, so it never reaches a log.

Prints one JSON line: {"ok", "minutes", "failed_step", "error", "steps"}.
Standard library only.
"""

import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

LIMIT = 30 * 60  # seconds; a run that fails or gets here counts as 30 minutes
READY = re.compile(r"Worker \S+ ready")
STEP = re.compile(r"^\++@(\d+\.\d+)@ (.*)$", re.M)


def blocks(markdown: str) -> list[str]:
    found = re.search(r"<!-- quickstart:start -->(.*?)<!-- quickstart:end -->", markdown, re.S)
    if not found:
        raise ValueError("no quickstart markers")
    out = re.findall(r"^```bash\n(.*?)^```", found.group(1), re.S | re.M)
    if len(out) != 2:
        raise ValueError(f"expected 2 bash blocks in the quickstart, found {len(out)}")
    return [re.sub(r"^export ANTHROPIC_API_KEY=.*$", ": export ANTHROPIC_API_KEY", b, flags=re.M) for b in out]


def start(block: str, cwd: Path, log: Path) -> subprocess.Popen:
    # -e: a person would stop at the first command that fails.
    # The trace prints each command with the time it started.
    script = "PS4='+@${EPOCHREALTIME}@ '; set -ex\n" + block
    return subprocess.Popen(["bash", "-c", script], cwd=cwd, stdin=subprocess.DEVNULL,
                            stdout=log.open("w"), stderr=subprocess.STDOUT, start_new_session=True)


def steps(log: str, end: float) -> list[dict]:
    seen = [(float(t), cmd) for t, cmd in STEP.findall(log)]
    ends = [t for t, _ in seen[1:]] + [end]
    return [{"command": cmd, "seconds": round(e - t, 1)} for (t, cmd), e in zip(seen, ends)]


def replied() -> bool:
    """Whether the dev server holds a completed run with a reply."""
    state = json.loads((Path.home() / ".nornsctl/dev/state.json").read_text())
    state = {k.lower().replace("_", ""): v for k, v in state.items()}
    req = urllib.request.Request(state["url"] + "/api/v2/runs",
                                 headers={"Authorization": f"Bearer {state['apikey']}"})
    runs = json.load(urllib.request.urlopen(req, timeout=10))["data"]
    return any(r["status"] == "completed" and r.get("output") for r in runs)


def tail(log: str) -> str:
    lines = [line for line in log.splitlines() if line.strip() and not STEP.match(line)]
    return "\n".join(lines[-15:])[-1500:]


def main(path: str) -> dict:
    first, second = blocks(Path(path).read_text())
    cwd = Path(tempfile.mkdtemp())
    logs = [cwd / "terminal-1.log", cwd / "terminal-2.log"]
    began = time.time()
    done: list[dict] = []

    def failed(log: Path, error: str) -> dict:
        done.extend(steps(log.read_text(), time.time()))
        return {"ok": False, "minutes": LIMIT / 60, "failed_step": done[-1]["command"] if done else "",
                "error": f"{error}\n{tail(log.read_text())}", "steps": done}

    worker = start(first, cwd, logs[0])
    client = None
    try:
        while not READY.search(logs[0].read_text()):
            if worker.poll() is not None:
                return failed(logs[0], f"exited with {worker.returncode} before the worker was ready")
            if time.time() - began > LIMIT:
                return failed(logs[0], "the worker was not ready in time")
            time.sleep(0.5)
        done.extend(steps(logs[0].read_text(), time.time()))

        client = start(second, cwd, logs[1])
        try:
            code = client.wait(timeout=max(1, LIMIT - (time.time() - began)))
        except subprocess.TimeoutExpired:
            return failed(logs[1], "no reply in time")
        ended = time.time()
        if code != 0:
            return failed(logs[1], f"exited with {code}")
        if not replied():
            print(tail(logs[0].read_text()), file=sys.stderr)
            return failed(logs[1], "the client finished without a completed run")
        done.extend(steps(logs[1].read_text(), ended))
        return {"ok": True, "minutes": round((ended - began) / 60, 2), "failed_step": "", "error": "", "steps": done}
    finally:
        for p in (worker, client):
            if p and p.poll() is None:
                os.killpg(p.pid, signal.SIGTERM)


if __name__ == "__main__":
    print(json.dumps(main(sys.argv[1])))
