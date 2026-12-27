"""The fixture dogfood task: plays Claude Code against the fixture pages (ofs-57v.11).

Navigates the hidden browser to two fixture pages through the real helper and app, then writes the
titles it saw to $OFFSTAGE_DOGFOOD_WORKDIR/result.json for the task's success check.
"""

import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/e2e"))
import mcp_relay_scenarios as relay  # noqa: E402  (importing it reads the helper's identifiers)

ORIGIN = f"http://127.0.0.1:{os.environ.get('FIXTURE_PORT1', '18461')}"
SERVE = ROOT / "harness/fixtures/serve.zsh"
PAGES = ["nav-target.html", "states.html"]


def title_of(reply: dict) -> str:
    text = reply["result"]["content"][0]["text"]
    return next((line.split(": ", 1)[1] for line in text.splitlines() if line.startswith("title: ")), "")


def main() -> int:
    started = subprocess.run(["/bin/zsh", str(SERVE), "--start"], capture_output=True, text=True, timeout=30)
    if started.returncode != 0:
        print(f"fixture server did not start: {started.stderr.strip()}", file=sys.stderr)
        return 1
    helper = relay.Helper()
    try:
        if helper.handshake() is None:
            print("initialize was not answered", file=sys.stderr)
            return 1
        titles = []
        for page in PAGES:
            reply = helper.call("navigate", {"url": f"{ORIGIN}/{page}"}, timeout=60)
            if not reply or reply["result"].get("isError"):
                print(f"navigate {page} failed: {reply}", file=sys.stderr)
                return 1
            titles.append(title_of(reply))
    finally:
        helper.stop()
        if "already running" not in started.stdout:
            subprocess.run(["/bin/zsh", str(SERVE), "--stop"], capture_output=True, timeout=30)
    Path(os.environ["OFFSTAGE_DOGFOOD_WORKDIR"], "result.json").write_text(json.dumps({"titles": titles}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
