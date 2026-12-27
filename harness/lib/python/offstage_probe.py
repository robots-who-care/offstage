"""Drives the M2 spike probe (offstage-probe) from Python, one command per call.

The local spike runners (spikes/07-persistence/local_fixture.py, spikes/10-handoff/local_fixture.py)
use it; the sitting itself uses the same commands from the shell (docs/m2-sitting.md).
"""
import hashlib
import json
import os
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BINARY = ROOT / "build/swiftpm/release/offstage-probe"
WRAPPER = ROOT / "scripts/probe.zsh"


class ProbeError(RuntimeError):
    """A command the probe answered with ok: false, or a probe that did not answer."""


class Probe:
    """One running probe, addressed by its --probe name."""

    def __init__(self, name):
        self.name = name

    def start(self, *serve_args):
        result = subprocess.run([str(WRAPPER), "start", "--probe", self.name, *serve_args],
                                capture_output=True, text=True)
        if result.returncode != 0:
            raise ProbeError(f"probe {self.name} did not start: {result.stderr.strip()}")

    def stop(self):
        subprocess.run([str(WRAPPER), "stop", "--probe", self.name], capture_output=True, text=True)

    def call(self, command, **arguments):
        """The whole reply: {ok, ms, result | error, roundTripMs}. Keyword names map to flags
        (session_name -> --session-name); True is a bare flag, None and False are left out."""
        argv = [str(BINARY), command, "--probe", self.name]
        for key, value in arguments.items():
            if value is None or value is False:
                continue
            flag = "--" + key.replace("_", "-")
            argv.append(flag if value is True else f"{flag}={value}")
        result = subprocess.run(argv, capture_output=True, text=True)
        if not result.stdout.strip():
            raise ProbeError(f"{command}: no reply ({result.stderr.strip()})")
        return json.loads(result.stdout)

    def ok(self, command, **arguments):
        """The result of a command that must succeed, with its wall time added as _ms."""
        reply = self.call(command, **arguments)
        if not reply.get("ok"):
            raise ProbeError(f"{command}: {reply.get('error')}")
        result = reply.get("result") or {}
        result["_ms"] = reply.get("ms")
        return result


def pause(seconds):
    """Lets the page finish what a click started (fetches, storage writes)."""
    time.sleep(seconds)


def run_metadata(probe):
    """What identifies a results file: sources, OS, WebKit and time."""
    sources = sorted((ROOT / "Sources/offstage-probe").glob("*.swift"))
    digest = hashlib.sha256(b"".join(path.read_bytes() for path in sources)).hexdigest()[:12]
    head = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    dirty = subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain", "--", "Sources/offstage-probe",
                            "harness/fixtures"], capture_output=True, text=True).stdout.strip()
    ping = probe.ok("ping")
    return {
        "git_sha": head if not dirty else f"uncommitted-{digest}",
        "macos": ping.get("macOS"),
        "macos_build": subprocess.run(["sw_vers", "-buildVersion"], capture_output=True, text=True).stdout.strip(),
        "webkit_version": ping.get("webKit"),
        "timestamp": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "load_average": [round(x, 2) for x in os.getloadavg()],
        "fixture": "local fixture server (harness/fixtures/server.py)",
    }


def write_results(path, payload):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=1, sort_keys=True) + "\n")
