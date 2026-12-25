"""Runs the docs' example for each SDK against a real Norns, the way a reader would.

For Python, TypeScript and Elixir: installs the published SDK with the page's
own install line, starts the page's worker, then runs its client. An example
passes when both answers it prints come from the tool in the page, which
takes a working worker, client and event stream.

Needs a Norns server in NORNS_URL and NORNS_API_KEY. Model calls go to a
stand-in on this machine that speaks Anthropic's API, calls the page's
tool and then repeats what it returned, so no key is needed and an outage at
the provider can't fail the run.

Prints one JSON line: {language: {"ok", "version", "failed_step", "error"}}.
Standard library only.
"""

import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PAGES = Path("site/src/content/docs/sdks")
FENCES = {"python": "python", "typescript": "ts", "elixir": "elixir"}
TOOL = "lookup_order"  # the tool every page defines


class Model(BaseHTTPRequestHandler):
    """Anthropic's Messages API, as far as the examples use it."""

    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        time.sleep(1)  # as a fast model would: clients that follow a run join it after it started
        last = body["messages"][-1]["content"]
        results = [b for b in last if b.get("type") == "tool_result"] if isinstance(last, list) else []
        if results:
            said = results[-1]["content"]
            said = said if isinstance(said, str) else " ".join(b.get("text", "") for b in said)
            content, stop = [{"type": "text", "text": f"Answer: {said}"}], "end_turn"
        else:
            tool = next(t for t in body["tools"] if t["name"] == TOOL)
            args = {name: "42" for name in tool["input_schema"].get("required", [])}
            content = [{"type": "tool_use", "id": f"toolu_{time.time_ns()}", "name": tool["name"], "input": args}]
            stop = "tool_use"
        out = json.dumps({"id": "msg_1", "type": "message", "role": "assistant", "model": body["model"],
                          "content": content, "stop_reason": stop, "stop_sequence": None,
                          "usage": {"input_tokens": 1, "output_tokens": 1}}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


class Failed(Exception):
    def __init__(self, step: str, error: str):
        super().__init__(error)
        self.step = step


def sections(language: str) -> dict[str, list[str]]:
    """The page's code blocks in its SDK's language, by heading ("" is the top)."""
    text = (PAGES / f"{language}.md").read_text()
    out: dict[str, list[str]] = {}
    for part in re.split(r"^## ", "\n" + text, flags=re.M):
        heading = part.split("\n", 1)[0]
        fences = f"{FENCES[language]}|bash" if not heading else FENCES[language]
        out[heading] = re.findall(rf"^```(?:{fences})\n(.*?)^```", part, re.S | re.M)
    for heading in ("", "Worker", "Client"):
        if not out.get(heading):
            raise Failed("read the page", f"no example under {heading or 'the title'!r}")
    return out


def tail(text: str) -> str:
    return "\n".join([line for line in text.splitlines() if line.strip()][-15:])[-1500:]


def run(step: str, command: str, cwd: Path, env: dict, limit: int) -> str:
    try:
        done = subprocess.run(["bash", "-ec", command], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=limit)
    except subprocess.TimeoutExpired as e:
        raise Failed(step, tail((e.stdout or b"").decode(errors="replace")) + f"\nstill running after {limit} seconds") from None
    if done.returncode:
        raise Failed(step, tail(done.stdout))
    return done.stdout


def workers() -> int:
    req = urllib.request.Request(os.environ["NORNS_URL"] + "/api/v2/workers",
                                 headers={"Authorization": f"Bearer {os.environ['NORNS_API_KEY']}"})
    return len(json.load(urllib.request.urlopen(req, timeout=10))["data"])


def example(cwd: Path, env: dict, worker: str, client: str) -> None:
    before = workers()
    log = cwd / "worker.log"
    process = subprocess.Popen(["bash", "-c", f"exec {worker}"], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                               stdout=log.open("w"), stderr=subprocess.STDOUT, start_new_session=True)
    try:
        deadline = time.time() + 120
        while workers() <= before:
            if process.poll() is not None or time.time() > deadline:
                raise Failed("start the worker", tail(log.read_text()) + "\nthe worker never connected")
            time.sleep(1)
        said = run("run the client", client, cwd, env, 120)
        if said.lower().count("shipped yesterday") < 2:
            raise Failed("run the client", tail(said) + "\nexpected the tool's result in both answers")
    finally:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()
        for _ in range(60):  # the next example counts workers from here
            if workers() <= before:
                break
            time.sleep(1)


def python(cwd: Path, env: dict, page: dict) -> tuple[str, str, str]:
    env["PATH"] = f"{cwd}/venv/bin:{env['PATH']}"
    run("install", f"python3 -m venv venv\n{page[''][0]}", cwd, env, 600)
    version = run("install", "python -c 'from importlib.metadata import version; print(version(\"norns-sdk\"))'", cwd, env, 60)
    (cwd / "worker.py").write_text(page["Worker"][0])
    (cwd / "client.py").write_text("\n".join(page["Client"]))
    return version, "python worker.py", "python client.py"


def typescript(cwd: Path, env: dict, page: dict) -> tuple[str, str, str]:
    (cwd / "package.json").write_text('{"type": "module"}')
    run("install", f"{page[''][0]}\nnpm install tsx", cwd, env, 600)
    version = json.loads((cwd / "node_modules/norns-sdk/package.json").read_text())["version"]
    (cwd / "worker.ts").write_text(page["Worker"][0])
    (cwd / "client.ts").write_text("\n".join(page["Client"]))
    return version, "npx tsx worker.ts", "npx tsx client.ts"


def elixir(cwd: Path, env: dict, page: dict) -> tuple[str, str, str]:
    tool, worker = page["Worker"]
    (cwd / "lib").mkdir()
    (cwd / "config").mkdir()
    (cwd / "mix.exs").write_text(
        "defmodule Example.MixProject do\n  use Mix.Project\n"
        '  def project, do: [app: :example, version: "0.1.0", deps: deps()]\n'
        "  def application, do: [extra_applications: [:logger]]\n"
        f"  defp deps, do: [{page[''][0].strip()}]\nend\n")
    (cwd / "config/config.exs").write_text(
        f'import Config\nconfig :req_llm, :anthropic, base_url: "{env["ANTHROPIC_API_BASE"]}"\n')
    (cwd / "lib/tool.ex").write_text(tool)
    (cwd / "worker.exs").write_text(
        f"{worker}\n{{:ok, _}} = Supervisor.start_link(children, strategy: :one_for_one)\nProcess.sleep(:infinity)\n")
    (cwd / "client.exs").write_text("\n".join(page["Client"]))
    run("install", "mix local.hex --force --if-missing\nmix local.rebar --force --if-missing\nmix deps.get\nmix compile", cwd, env, 900)
    version = re.search(r'"norns_sdk": \{:hex, :norns_sdk, "([^"]+)"', (cwd / "mix.lock").read_text())[1]
    return version, "mix run worker.exs", "mix run client.exs"


def check(language: str, base: str) -> dict:
    cwd = Path(tempfile.mkdtemp(prefix=f"docs-{language}-"))
    env = {**os.environ, "ANTHROPIC_API_KEY": "stand-in", "ANTHROPIC_API_BASE": base, "ANTHROPIC_BASE_URL": f"{base}/v1"}
    version = ""
    try:
        version, worker, client = globals()[language](cwd, env, sections(language))
        version = version.strip()
        example(cwd, env, worker, client)
    except Failed as e:
        return {"ok": False, "version": version, "failed_step": e.step, "error": str(e)}
    except Exception as e:  # a page this script can't follow is a failure too, and must not hide the others
        return {"ok": False, "version": version, "failed_step": "the check itself", "error": f"{type(e).__name__}: {e}"}
    return {"ok": True, "version": version}


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    wanted = sys.argv[1:] or list(FENCES)
    print(json.dumps({name: check(name, f"http://127.0.0.1:{server.server_port}") for name in wanted}))
