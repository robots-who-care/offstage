"""A run's record for the leak gate (ofs-57v.10): `harness/e2e.zsh --record <dir>` keeps, in `<dir>`, everything the run
could have leaked a secret into that would otherwise be gone when it ends, and harness/leaks.zsh searches it.

What it keeps:
- helpers/<session>/: each relay helper's scratch folder: every line the helper sent the runner (received-*.jsonl, the tool
  responses as Claude Code would get them, unredacted), its OFFSTAGE_MCP_TRACE (trace-*.jsonl) and its event log
  (helper-*.jsonl).
- spill/<session>/: a copy of each session's spill folder, taken when each case ends, before its helpers stop and the
  runner ends its sessions (the app deletes the folder once the session ends for good), and again at the end of the run.
- downloads/<folder>/: a copy of every downloads folder a reply named.
- run.json: the run's window, its sessions, the app's process ids and the WebKit processes it used (from the status report
  after each case, read only while the app runs, since reading starts it), each case's window, the state folder's paths,
  and creds.json's SHA-256, so the gate knows the values it searches for are the run's.
- report.json: the runner's report.

The record holds whatever the run leaked, so it belongs under build/ (ignored by git) and goes nowhere else.
"""

import hashlib
import json
import os
import re
import shutil
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CREDS = ROOT / "harness/fixtures/creds.json"
STATE_FOLDER = Path.home() / "Library/Application Support/Offstage"
RECORD_FORMAT = "offstage-e2e-record-1"
NAME_CHARACTERS = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
HELPER_FILES = ("received-", "trace-", "helper-")


def safe_session_name(session):
    """The spill folder's name for a session, as the app's spill store makes it: its ASCII letters, digits, - and _, at most
    64, or "session" when none is left."""
    kept = "".join(ch for ch in session if ch in NAME_CHARACTERS)[:64]
    return kept or "session"


def regular_files(folder):
    """Every regular file under `folder`, sorted. Symbolic links are neither followed nor listed."""
    found = []
    for directory, subdirectories, files in os.walk(folder, followlinks=False):
        subdirectories.sort()
        for name in sorted(files):
            path = Path(directory) / name
            if path.is_file() and not path.is_symlink():
                found.append(path)
    return found


def copy_tree(source, target):
    """Copies the regular files under `source` into `target`, keeping their relative paths and leaving files already there
    alone. Returns how many it copied. A folder that is gone (or a file that goes while it copies) copies nothing."""
    copied = 0
    if not source.is_dir() or source.is_symlink():
        return 0
    for path in regular_files(source):
        destination = target / path.relative_to(source)
        if destination.exists():
            continue
        try:
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, destination)
            copied += 1
        except OSError:
            continue
    return copied


def downloads_named(text, downloads_root):
    """The names of the session downloads folders under `downloads_root` that `text` (reply lines, where a slash may be
    JSON-escaped as \\/) names."""
    root = re.escape(str(downloads_root)).replace("/", r"\\?/")
    return set(re.findall(root + r"\\?/([A-Za-z0-9_-]{1,64})(?=\\?/)", text))


def process_entries(value):
    """Every {pid, name} entry of a list named *processes anywhere in a status report."""
    found = []
    if isinstance(value, dict):
        for key, item in value.items():
            if key.endswith("processes") and isinstance(item, list):
                found += [{"pid": entry["pid"], "name": str(entry.get("name") or entry.get("role") or "")}
                          for entry in item if isinstance(entry, dict) and isinstance(entry.get("pid"), int)]
            else:
                found += process_entries(item)
    elif isinstance(value, list):
        for item in value:
            found += process_entries(item)
    return found


def folder_problem(folder):
    """Why `folder` cannot take a record (it exists and is not an empty folder), or ""."""
    if folder.exists() and (not folder.is_dir() or any(folder.iterdir())):
        return f"{folder} already exists and is not an empty folder; name a new one"
    return ""


class RunRecorder:
    """Builds a record while the runner runs. `status` reads the app's status report and `app_running` says whether the
    app runs (the recorder reads the status only then: reading would start it)."""

    def __init__(self, folder, scratch, suite, provider, route, status, app_running, identifiers,
                 state_folder=STATE_FOLDER, creds=CREDS):
        self.folder = Path(folder)
        self.scratch = Path(scratch)
        self.suite, self.provider, self.route = suite, provider, route
        self.status, self.app_running = status, app_running
        self.identifiers = identifiers or {}
        self.state_folder = Path(state_folder)
        self.creds = Path(creds)
        self.started = time.time()
        self.ended = None
        self.sessions = set()
        self.processes = {}
        self.cases = []
        self.folder.mkdir(parents=True, exist_ok=True)

    @property
    def spill_root(self):
        return self.state_folder / "spill"

    @property
    def downloads_root(self):
        return self.state_folder / "downloads"

    def case_ending(self, sessions):
        """Called when a case's checks are done and before its helpers stop and its sessions end: copies each session's
        spill folder and notes the processes the app reports."""
        for session in sessions:
            self.sessions.add(session)
            self.copy_spill(session)
        if self.app_running():
            try:
                report = self.status() or {}
            except Exception:  # noqa: BLE001 - a status the app cannot give leaves the record with fewer pids
                report = {}
            for entry in process_entries(report):
                self.processes.setdefault(entry["pid"], entry["name"])

    def copy_spill(self, session):
        name = safe_session_name(session)
        return copy_tree(self.spill_root / name, self.folder / "spill" / name)

    def case_done(self, result):
        self.cases.append({key: result.get(key) for key in ("suite", "id", "status", "window")})

    def copy_helpers(self):
        """Copies each helper's scratch folder files (received, trace and helper logs) and notes its session. Must run
        before the runner removes its scratch folder; the run's window closes here."""
        self.ended = time.time()
        helpers = self.folder / "helpers"
        for source in sorted(self.scratch.iterdir()) if self.scratch.is_dir() else []:
            if not source.is_dir() or source.is_symlink():
                continue
            files = [path for path in sorted(source.iterdir())
                     if path.is_file() and not path.is_symlink() and path.name.startswith(HELPER_FILES)]
            if not files:
                continue
            self.sessions.add(source.name)
            (helpers / source.name).mkdir(parents=True, exist_ok=True)
            for path in files:
                shutil.copy2(path, helpers / source.name / path.name)

    def finish(self, report, app_pids):
        """Copies the remaining spill folders and the downloads folders the replies named, and writes run.json and
        report.json. Call `copy_helpers` first."""
        ended = self.ended or time.time()
        helpers = self.folder / "helpers"
        for session in sorted(self.sessions):
            self.copy_spill(session)
        names = set()
        for path in sorted(helpers.glob("*/received-*.jsonl")):
            names |= downloads_named(path.read_text(errors="replace"), self.downloads_root)
        for name in sorted(names):
            copy_tree(self.downloads_root / name, self.folder / "downloads" / name)
        try:
            creds_digest = hashlib.sha256(self.creds.read_bytes()).hexdigest()
        except OSError:
            creds_digest = None
        run = {"format": RECORD_FORMAT, "suite": self.suite, "provider": self.provider, "route": self.route,
               "started": round(self.started, 3), "ended": round(ended, 3), "sessions": sorted(self.sessions),
               "app_pids": sorted(pid for pid in app_pids if isinstance(pid, int)),
               "processes": [{"pid": pid, "name": name} for pid, name in sorted(self.processes.items())],
               "state_folder": str(self.state_folder), "spill_root": str(self.spill_root),
               "downloads_root": str(self.downloads_root), "downloads_folders": sorted(names),
               "bundle_identifier": self.identifiers.get("bundleIdentifier"), "log_subsystem": self.identifiers.get("logSubsystem"),
               "creds": str(self.creds), "creds_sha256": creds_digest, "cases": self.cases}
        (self.folder / "run.json").write_text(json.dumps(run, indent=2, sort_keys=True) + "\n")
        (self.folder / "report.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
        return run
