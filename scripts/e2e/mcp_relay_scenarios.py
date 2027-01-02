"""End-to-end checks for the relay helper and the app's MCP host (ofs-faf.7, .8, .9).

Run through scripts/test-mcp-relay.zsh. Each scenario starts the real, signed offstage-mcp from the
app bundle against the real app (launchd starts it on demand) and plays Claude Code's side of
the stdio conversation. Nothing is shown on screen. Output is one JSON line per check; the exit
status is 1 when any check failed.

Environment:
  OFFSTAGE_BUNDLE      path to Offstage.app (default build/Offstage.app)
  OFFSTAGE_UNSIGNED    path to an unsigned (linker-signed) offstage-mcp for the refusal checks
  OFFSTAGE_CODESIGN_IDENTITY   identity for the wrong-identifier helper (optional)
"""

import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUNDLE = Path(os.environ.get("OFFSTAGE_BUNDLE", ROOT / "build/Offstage.app"))
HELPER = BUNDLE / "Contents/MacOS/offstage-mcp"
IDENTIFIERS = json.loads(subprocess.check_output([str(HELPER), "--identifiers"]))
LABEL = IDENTIFIERS["launchAgentLabel"]
SUBSYSTEM = IDENTIFIERS["logSubsystem"]
SCRATCH = Path(tempfile.mkdtemp(prefix="offstage-e2e-"))
V1_TOOLS = ["navigate", "read", "click", "dialog", "upload", "fill", "press", "wait", "evaluate", "fetch", "requests",
            "steps", "tabs", "screenshot", "console", "pdf", "sign_in", "fill_totp", "request_human", "close"]
RETRYABLE_CODE = -32050

failures = 0


def check(scenario, name, passed, detail=""):
    global failures
    if not passed:
        failures += 1
    print(json.dumps({"scenario": scenario, "check": name, "pass": bool(passed), "detail": detail}), flush=True)


# Set to 1 in every helper's environment unless a case asks for saved logins: the app then gives the session's browser a
# store that keeps nothing, whatever its profile, so an end-to-end run never leaves a profile's persistent store or an
# entry in the app's profile-stores.json (ofs-5mq.2). `--dev-store` still gives a session the store a case made.
TEST_EPHEMERAL = "OFFSTAGE_TEST_EPHEMERAL"


def clean_environment(session, project, persistent=False):
    """The helper's environment: the runner's, without Claude's variables, OFFSTAGE_PROFILE or OFFSTAGE_TEST_EPHEMERAL, with
    the session and project set, and with OFFSTAGE_TEST_EPHEMERAL=1 unless `persistent` (a case that tests saved logins
    on purpose, and removes the store it made)."""
    # OFFSTAGE_PROFILE never leaks in from the runner's own environment; a scenario sets it on purpose.
    environment = {k: v for k, v in os.environ.items()
                   if not k.startswith(("CLAUDE", "MCP_")) and k not in ("OFFSTAGE_PROFILE", TEST_EPHEMERAL)}
    environment["CLAUDE_CODE_SESSION_ID"] = session
    environment["CLAUDE_PROJECT_DIR"] = str(project)
    if not persistent:
        environment[TEST_EPHEMERAL] = "1"
    return environment


class Helper:
    """The relay helper as Claude Code runs it, driven over its stdio. `arguments` are the relay's own
    (`--profile <name>`), `environment` adds variables (`OFFSTAGE_PROFILE`), and `project` replaces the
    default project folder (the scratch folder named after the session, which also holds the logs). Its session keeps no
    logins (OFFSTAGE_TEST_EPHEMERAL=1) unless `persistent`, which gives it its profile's saved logins as a person's session
    gets them: a case that asks for it removes the profile's store when it ends (`dev_forget_profile_store`).

    Requests may come from several threads at once, as subagents share their parent's connection: each takes the
    next id and writes its line under one lock, and waits for the response with its own id.

    Every line the helper sends goes, as it came, to received-<id>.jsonl in the session's scratch folder too: the replies
    Claude Code would get, which `harness/e2e.zsh --record` keeps for the leak gate (harness/leaks.zsh, ofs-57v.10).

    Each function in `session_observers` is called with the session id of every helper as it starts, on the thread that
    started it: the e2e runner learns there which sessions each case started, to end them after the case (ofs-8d4)."""

    session_observers = []

    def __init__(self, binary=HELPER, session=None, trace=False, arguments=(), environment=None, project=None,
                 persistent=False):
        self.session = session or f"e2e-{uuid.uuid4().hex[:12]}"
        logs = SCRATCH / self.session
        logs.mkdir(parents=True, exist_ok=True)
        self.project = Path(project) if project else logs
        environment_ = clean_environment(self.session, self.project, persistent=persistent)
        environment_.update(environment or {})
        self.trace_path = logs / f"trace-{uuid.uuid4().hex[:6]}.jsonl"
        self.log_path = logs / f"helper-{uuid.uuid4().hex[:6]}.jsonl"
        self.received_path = logs / f"received-{uuid.uuid4().hex[:6]}.jsonl"
        environment_["OFFSTAGE_MCP_TRACE"] = str(self.trace_path)
        environment_["OFFSTAGE_MCP_HELPER_LOG"] = str(self.log_path)
        cwd = self.project if self.project.is_dir() else logs
        self.process = subprocess.Popen([str(binary), *arguments], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, cwd=cwd, env=environment_)
        for observer in list(type(self).session_observers):
            observer(self.session)
        self.lines = []
        self.sent = []
        self._condition = threading.Condition()
        self._sending = threading.RLock()
        threading.Thread(target=self._read, daemon=True).start()
        self._next_id = 0

    def _read(self):
        with open(self.received_path, "ab") as received:
            for raw in self.process.stdout:
                received.write(raw if raw.endswith(b"\n") else raw + b"\n")
                received.flush()
                with self._condition:
                    self.lines.append((time.monotonic(), raw.rstrip(b"\n")))
                    self._condition.notify_all()

    def send(self, message):
        raw = message if isinstance(message, bytes) else json.dumps(message, separators=(",", ":")).encode()
        with self._sending:
            self.sent.append(raw)
            self.process.stdin.write(raw + b"\n")
            self.process.stdin.flush()

    def request(self, method, params=None, timeout=15):
        return self.wait_for_response(self.start_request(method, params), timeout)

    def start_request(self, method, params=None):
        """Sends a request without waiting for its response; returns its id, for `wait_for_response` or a cancellation."""
        with self._sending:
            self._next_id += 1
            request_id = self._next_id
            self.send({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params or {}})
        return request_id

    def notifications(self, method):
        """The notifications with that method the server sent so far, as (monotonic time, params) pairs, in order."""
        with self._condition:
            lines = list(self.lines)
        found = []
        for at, raw in lines:
            message = json.loads(raw)
            if message.get("method") == method and "id" not in message:
                found.append((at, message.get("params") or {}))
        return found

    def wait_for_response(self, request_id, timeout=15):
        deadline = time.monotonic() + timeout
        with self._condition:
            while True:
                for _, raw in self.lines:
                    message = json.loads(raw)
                    if message.get("id") == request_id and "method" not in message:
                        return message
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                self._condition.wait(remaining)

    def handshake(self):
        reply = self.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                            "clientInfo": {"name": "e2e-claude", "version": "1"}})
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        return reply

    def call(self, tool, arguments=None, timeout=15):
        return self.request("tools/call", {"name": tool, "arguments": arguments or {}}, timeout)

    def list_tools(self):
        reply = self.request("tools/list")
        return [tool["name"] for tool in reply["result"]["tools"]] if reply and "result" in reply else None

    def trace_lines(self, direction):
        if not self.trace_path.exists():
            return []
        records = [json.loads(line) for line in self.trace_path.read_text().splitlines() if line]
        return [record["line"].encode() for record in records if record["dir"] == direction]

    def stop(self):
        """Kills the helper. Its session only detaches: the app keeps it, listed as detached in its menu, until the keep time
        runs out or it is ended (`dev_session_hook(session, "--dev-end-session")`; the e2e runner ends each case's)."""
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()


def app_status(binary=HELPER):
    """The app's session listing through the helper binary, or None when the app refused it."""
    result = subprocess.run([str(binary), "--status"], capture_output=True, text=True, timeout=45)
    return json.loads(result.stdout) if result.returncode == 0 and result.stdout.strip() else None


def session_record(status, session):
    return next((s for s in (status or {}).get("sessions", []) if s["claudeSessionID"] == session), None)


def app_log(minutes=10, start=None, message_contains=None):
    """The app's log lines from the last `minutes`, or from `start` (a local "%Y-%m-%d %H:%M:%S"
    time) when given. A fixed start cannot slide past a line when the reading is slow, as `--last`
    can (a Mac that sleeps or dark-wakes during a run). `message_contains` (a plain text) keeps only the lines whose
    message holds it, so the log reading has less to format."""
    window = ["--start", start] if start else ["--last", f"{minutes}m"]
    predicate = f'subsystem == "{SUBSYSTEM}"'
    if message_contains:
        predicate += f' AND eventMessage CONTAINS "{message_contains}"'
    command = ["log", "show", "--info", *window, "--style", "compact", "--predicate", predicate]
    return subprocess.run(command, capture_output=True, text=True, timeout=120).stdout


def dev_hosting(session, mode, binary=HELPER):
    """Switches the tabs of `session` to `mode` (live or hidden) in a dev-signed app, through
    `offstage-mcp --dev-hosting`. The helper names the session by its CLAUDE_CODE_SESSION_ID, so it
    runs with that variable set. Returns the app's JSON answer, or {"error": ...}."""
    environment = clean_environment(session, SCRATCH)
    result = subprocess.run([str(binary), "--dev-hosting", mode], capture_output=True, text=True,
                            timeout=60, env=environment)
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    return json.loads(result.stdout)


def dev_idle(session, spec, binary=HELPER):
    """Gives `session` its own idle tier timeouts in a dev-signed app, through `offstage-mcp --dev-idle` (ofs-3jg.4):
    `spec` is "<tier 1 s>[,<tier 2 s>[,<tier 3 s>]]" (a tier left out keeps the product's value; each at most a day, in
    order), "default" for the product's values, or "status" to only read the session's idle state. Setting either starts
    a new idle period from now unless a call, a reveal, a handoff or a question holds the clock. "cap=<n>" sets the app's
    loaded-session cap for every session and "cap=default" puts the product's back (ofs-3jg.8). Returns the app's JSON
    answer ({"idle": {...}}, the session's `idle` as `status --json` shows it), or {"error": ...}."""
    environment = clean_environment(session, SCRATCH)
    result = subprocess.run([str(binary), "--dev-idle", spec], capture_output=True, text=True, timeout=60, env=environment)
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    return json.loads(result.stdout)


def dev_input_route(session, route, missing=(), binary=HELPER, faults=()):
    """Pins the input route of `session` (auto, spi, nsevent or script), with `missing` private symbols treated as
    missing, in a dev-signed app, through `offstage-mcp --dev-input-route` (ofs-5uz.3). `faults` names dev input faults
    for the pin (`whole-text-key-press`: per-key text entry sends the whole text as one key press, which WebKit types
    character by character and answers with a summary that quotes the text; ofs-57v.10). The pin waits for the session's
    browser if it has none yet. Returns the app's JSON answer, or {"error": ...}."""
    environment = clean_environment(session, SCRATCH)
    arguments = ["--dev-input-route", route] + (["--missing", ",".join(missing)] if missing else [])
    arguments += ["--fault", ",".join(faults)] if faults else []
    result = subprocess.run([str(binary), *arguments], capture_output=True, text=True, timeout=60, env=environment)
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    return json.loads(result.stdout)


def dev_spi_disable(names, binary=HELPER):
    """Treats the private symbols in `names` (entries of OFFSTAGE_SPI_DISABLE: a full identifier such as
    `-[WKHTTPCookieStore _flushCookiesToDiskWithCompletionHandler:]`, a runtime name, or a selector prefix) as missing
    in the running dev-signed app, until it quits, through `offstage-mcp --dev-spi-disable`. Returns the app's JSON
    answer (`entries`, and `unusable`: the SPIFeature raw values now unusable), or {"error": ...}. A name that matches
    no header symbol is an error and changes nothing."""
    result = subprocess.run([str(binary), "--dev-spi-disable", ",".join(names)], capture_output=True, text=True, timeout=60)
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    return json.loads(result.stdout)


def dev_credential_provider(name, binary=HELPER):
    """Makes `name` (1password, or fixture in a dev build) the app's credential provider until it quits, in a dev-signed app,
    through `offstage-mcp --dev-credential-provider` (ofs-57v.3). Returns the app's JSON answer (`provider`, `previous`,
    `state`, `detail` when the state has one, `available`), or {"error": ...}; a build without the fixture provider answers
    fixture with an error and changes nothing."""
    result = subprocess.run([str(binary), "--dev-credential-provider", name], capture_output=True, text=True, timeout=60)
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"error": f"not JSON: {result.stdout[:200]!r}"}


def dev_pause(state, binary=HELPER):
    """Pauses (on) or resumes (off) every session as the status menu's Pause Agents and Resume Agents do, or only
    reads the pause (status), in a dev-signed app, through `offstage-mcp --dev-pause` (ofs-ml8.13). The pause is stored in the
    app's settings.json, so it outlives the app process. Returns the app's JSON answer (`paused`, `refused_calls`,
    `refused_since_paused`, `refused_by_tool`, and `changed` for on and off), or {"error": ...}."""
    result = subprocess.run([str(binary), "--dev-pause", state], capture_output=True, text=True, timeout=60)
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"error": f"not JSON: {result.stdout[:200]!r}"}


def dev_approval(session, action, binary=HELPER):
    """Answers the person's approval of a login's first fill or a passkey (ofs-ml8.8, ofs-0y0.19) in `session` as the status
    menu's answers do, in a dev-signed app, through `offstage-mcp --dev-approval`: `allow` answers the session's oldest
    question as Allow for This Session, `allow-once` as Allow Once, `deny` as Deny, and `list` only reads them. The helper
    names the session by its CLAUDE_CODE_SESSION_ID.
    Returns the app's JSON answer (`pending`, the session's questions with `id`, `prompt`, `detail` and `choices`;
    `allowed`, how many logins the session allows; and for allow and deny `answered`, plus `choice` when it answered one),
    or {"error": ...}."""
    result = subprocess.run([str(binary), "--dev-approval", action], capture_output=True, text=True, timeout=60,
                            env=clean_environment(session, SCRATCH))
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"error": f"not JSON: {result.stdout[:200]!r}"}


def dev_handback(session, result="status", binary=HELPER):
    """Ends the pending `request_human` handoff of `session` (ofs-ml8.6) as the session window's Hand Back (`handed-back`)
    or Couldn't Do It (`couldnt`) would, in a dev-signed app, through `offstage-mcp --dev-handback <session> --result`, or
    only reads it (`status`). Returns the app's JSON answer (`pending`, the handoff still waiting, with `reason`,
    `taken_over` and `seconds_left`; `history`, the session's rows with `event`, `handoff`, `seconds` and
    `refused_actions`; and for handed-back and couldnt `ended`, plus `result` when one ended), or {"error": ...}."""
    result_ = subprocess.run([str(binary), "--dev-handback", session, "--result", result], capture_output=True, text=True,
                             timeout=60, env=clean_environment(session, SCRATCH))
    if result_.returncode != 0 or not result_.stdout.strip():
        return {"error": f"exit {result_.returncode}: {result_.stderr.strip()}"}
    try:
        return json.loads(result_.stdout)
    except json.JSONDecodeError:
        return {"error": f"not JSON: {result_.stdout[:200]!r}"}


def dev_login_offer(session, action, candidate=None, binary=HELPER):
    """Lists or answers the offer of a moved folder's saved logins for the profile of `session` (ofs-bkw), in a dev-signed
    app, through `offstage-mcp --dev-login-offer`: `carry` answers as Carry Over on the offer's notification or in Settings
    does (ofs-507), `decline` as Not Now,
    about the candidate named by its folder profile (`candidate`, needed when the offer lists several), and `list` only
    reads the offer. The helper names the session by its CLAUDE_CODE_SESSION_ID.
    Returns the app's JSON answer (`offers`, each candidate's `folder` and `profile`; for carry and decline `answered`,
    `outcome` and, for a carry, `closed_browsers`), or {"error": ...}."""
    arguments = [str(binary), "--dev-login-offer", action] + ([candidate] if candidate else [])
    result = subprocess.run(arguments, capture_output=True, text=True, timeout=60, env=clean_environment(session, SCRATCH))
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"error": f"not JSON: {result.stdout[:200]!r}"}


def dev_notifications(state, binary=HELPER):
    """Turns the system notifications of the waits on the person off for a test run (off), back on (on), or only reads them
    (status), in a dev-signed app, through `offstage-mcp --dev-notifications` (ofs-ml8.5). In the app's memory only, so a
    new app process posts again. Returns the app's JSON answer (`posting`: on, off_for_tests or unavailable;
    `authorization`, `authorization_requested`, `waits`, the counts, `last_click`, and `changed` for off and on), the
    app's {"error": ...} refusal, or {"error": ..., "no_answer": true} when no answer came back (the helper failed or timed
    out, so the app may have applied the change). Never raises."""
    try:
        result = subprocess.run([str(binary), "--dev-notifications", state], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as error:
        return {"error": f"{type(error).__name__}: {error}", "no_answer": True}
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}", "no_answer": True}
    try:
        answer = json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"error": f"not JSON: {result.stdout[:200]!r}", "no_answer": True}
    return answer if isinstance(answer, dict) else {"error": f"not a JSON object: {result.stdout[:200]!r}", "no_answer": True}


def dev_notification_click(notification_id, action=None, answer=False, binary=HELPER):
    """Rehearses a click on the notification of a wait on the person (ofs-ml8.5), in a dev-signed app, through
    `offstage-mcp --dev-notification-click`: the session's rows come first as for a click and the menu-or-fallback decision
    is made, but nothing is opened and no person span is held (`person_span` says a real click holds one). Returns the app's JSON answer (`clicked`, and `click` with
    `id`, `session`, `response`, `rehearsal`, `person_span`, `first_row_session`, `highlight` and `highlight_route`, but no
    `highlight_result`, since a rehearsal tries no highlight; or `reason`), or {"error": ...}.

    With `action` (ofs-ab4), one of the notification's Options instead: "show-in-menu" is rehearsed as a click (`click`
    with `action` "show_in_menu"); "allow" (Allow for This Session), "allow-once" or "deny" is decided as the person's
    answer would be and answers nothing, unless `answer` asks the app to answer the question through the dev approval path
    (`answer` with `choice`, `approval`, `offered`, `rehearsal`, `person_span`, `answered` and `reason`)."""
    arguments = ["--dev-notification-click", notification_id]
    if action is not None:
        arguments += ["--action", action] + (["--answer"] if answer else [])
    result = subprocess.run([str(binary), *arguments], capture_output=True, text=True, timeout=60)
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"error": f"not JSON: {result.stdout[:200]!r}"}


def status_report(windows=True, binary=HELPER):
    """`offstage-mcp status --json [--windows]` as a dict, or None when the app did not answer."""
    arguments = ["status", "--json"] + (["--windows"] if windows else [])
    result = subprocess.run([str(binary), *arguments], capture_output=True, text=True, timeout=60)
    return json.loads(result.stdout) if result.returncode == 0 and result.stdout.strip() else None


PROBE = ROOT / "build/harness/e2e-probe"
PROBE_SOURCE = ROOT / "harness/lib/swift/E2EProbe.swift"


def probe_path():
    """build/harness/e2e-probe, rebuilt when its source is newer (as harness/e2e.zsh does)."""
    if not PROBE.exists() or PROBE_SOURCE.stat().st_mtime > PROBE.stat().st_mtime:
        PROBE.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["nice", "-n", "15", "swiftc", "-O", str(PROBE_SOURCE), "-o", str(PROBE)], check=True, timeout=300)
    return PROBE


def listed_windows(pid):
    """Every window the window server lists for `pid`, on screen or not (CGWindowListCopyWindowInfo
    with optionAll), as the probe's {"count", "windows"} object."""
    output = subprocess.check_output([str(probe_path()), "--all-windows-of", str(pid)], text=True, timeout=30)
    return json.loads(output)


def wait_until(condition, timeout=10, interval=0.02):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(interval)
    return condition()


# MARK: - Scenarios


def fixture_server():
    """The skeleton suite's module, with the loopback fixture server (harness/fixtures/serve.zsh) started if needed: its
    ORIGIN, page titles and reply parsers. Scenarios that load pages use it, never a real site."""
    suites = str(ROOT / "harness/suites")
    if suites not in sys.path:
        sys.path.insert(0, suites)
    import skeleton

    skeleton.ensure_fixture_server()
    return skeleton


def scenario_roundtrip():
    name = "roundtrip"
    helper = Helper()
    check(name, "initialize answered", helper.handshake() is not None)
    names = helper.list_tools()
    check(name, "tools/list shows the 20 v1 tools in order", names == V1_TOOLS, names)
    skeleton = fixture_server()
    page = f"{skeleton.ORIGIN}/nav-target.html"
    reply = skeleton.Reply(helper.call("navigate", {"url": page}, timeout=60))
    check(name, "a call answers with the tool's own reply (navigate to a loopback fixture page)",
          not reply.is_error and reply.url == page and reply.title == skeleton.TARGET_TITLE, reply.text[:400])
    time.sleep(0.2)
    check(name, "every line Claude sent reached the relay byte for byte", helper.trace_lines("c2a") == helper.sent)
    received = [raw for _, raw in helper.lines]
    check(name, "every line the app sent was written to Claude byte for byte", helper.trace_lines("a2c") == received,
          f"{len(received)} lines")
    status = app_status()
    record = session_record(status, helper.session)
    check(name, "the app recorded the hello's session, project and cwd",
          record and Path(record["projectDirectory"]).resolve() == helper.project.resolve()
          and Path(record["currentDirectory"]).resolve() == helper.project.resolve()
          and record["lastHelperPID"] == helper.process.pid, record)
    log_pattern = re.compile(rf"hello: connection \d+ attach new session {helper.session} project \S+ cwd \S+ "
                             rf"helper {helper.process.pid} parent {os.getpid()} reconnect false")
    check(name, "the app's log shows the hello, with the helper and parent pids",
          wait_until(lambda: log_pattern.search(app_log(2)) is not None, timeout=20))
    check(name, "the call was counted against its own session", record and record["calls"] == {"navigate": 1}, record)
    helper.stop()


def exit_time_after(trigger, helper):
    started = time.monotonic()
    trigger()
    try:
        helper.process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        return None
    return (time.monotonic() - started) * 1000


def scenario_exits():
    name = "exits"
    for label, trigger in (("SIGINT", lambda h: h.process.send_signal(signal.SIGINT)),
                           ("stdin EOF", lambda h: h.process.stdin.close())):
        helper = Helper()
        helper.handshake()
        milliseconds = exit_time_after(lambda: trigger(helper), helper)
        check(name, f"exits within 100 ms on {label}", milliseconds is not None and milliseconds < 100,
              f"{milliseconds:.1f} ms, code {helper.process.returncode}" if milliseconds else "did not exit")
        check(name, f"exit code is 0 on {label}", helper.process.returncode == 0, helper.process.returncode)
        record = wait_until(lambda: (session_record(app_status(), helper.session) or {}).get("state") == "detached")
        status = session_record(app_status(), helper.session)
        check(name, f"the app records a detach, not a session end, after {label}",
              record and status["detachCount"] == 1 and status["state"] == "detached", status)

    # Parent exit: a middle process starts the helper with a stdin pipe the test keeps open, so only
    # the parent's death (not EOF) can end the helper.
    read_end, write_end = os.pipe()
    code = ("import subprocess,sys,time,os;"
            f"p=subprocess.Popen([{str(HELPER)!r}],stdin={read_end},stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);"
            "print(p.pid,flush=True);time.sleep(60)")
    middle = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, pass_fds=[read_end],
                              env=clean_environment(f"e2e-{uuid.uuid4().hex[:12]}", SCRATCH))
    os.close(read_end)
    helper_pid = int(middle.stdout.readline())
    time.sleep(1.0)  # let the helper set its watch and connect
    alive_before = process_exists(helper_pid)
    started = time.monotonic()
    middle.kill()
    gone = wait_until(lambda: not process_exists(helper_pid), timeout=5, interval=0.001)
    milliseconds = (time.monotonic() - started) * 1000
    os.close(write_end)
    check(name, "helper was running before its parent died", alive_before)
    check(name, "exits within 100 ms when its parent exits", gone and milliseconds < 100, f"{milliseconds:.1f} ms")


def process_exists(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def scenario_reattach():
    name = "reattach"
    first = Helper()
    first.handshake()
    first.stop()
    wait_until(lambda: (session_record(app_status(), first.session) or {}).get("state") == "detached")
    second = Helper(session=first.session)
    second.handshake()
    record = session_record(app_status(), first.session)
    check(name, "a new helper with the same session id reattaches", record and record["attachCount"] == 2
          and record["state"] == "attached", record)
    check(name, "the app logged attach reattach", wait_until(
        lambda: f"attach reattach session {first.session}" in app_log(2), timeout=20))
    second.stop()


def scenario_concurrent():
    """Two clients at once, each on its own session and its own loopback page: one navigates 15 times, the other reads
    its page 15 times. Every reply names its own client's page, and the app counts each client's calls on its own
    session only."""
    name = "concurrent"
    skeleton = fixture_server()
    navigator, reader = Helper(), Helper()
    for helper in (navigator, reader):
        helper.handshake()
    reader_page = f"{skeleton.ORIGIN}/nav-target.html?client=reader"
    opened = skeleton.Reply(reader.call("navigate", {"url": reader_page}, timeout=60))
    check(name, "the reading client opened its page", not opened.is_error and opened.url == reader_page, opened.text[:400])
    results = {}

    def navigate_all():
        results["navigate"] = []
        for index in range(15):
            page = f"{skeleton.ORIGIN}/nav-target.html?client=navigator&n={index}"
            reply = skeleton.Reply(navigator.call("navigate", {"url": page}, timeout=60))
            results["navigate"].append((page, reply))

    def read_all():
        results["read"] = [skeleton.ReadReply(reader.call("read", {"mode": "text"}, timeout=60)) for _ in range(15)]

    threads = [threading.Thread(target=navigate_all), threading.Thread(target=read_all)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    navigated = results.get("navigate", [])
    check(name, "the navigating client only ever got its own navigate answers, each for the page it asked for",
          len(navigated) == 15 and all(not reply.is_error and reply.url == page and reply.outcome == "Opened the page."
                                        for page, reply in navigated),
          [reply.text[:200] for page, reply in navigated if reply.is_error or reply.url != page][:3])
    reads = results.get("read", [])
    check(name, "the reading client only ever got read answers for its own page",
          len(reads) == 15 and all(not reply.is_error and reply.outcome.startswith("Read the page as text") and reply.url == reader_page
                                    for reply in reads),
          [reply.text[:200] for reply in reads if reply.is_error or reply.url != reader_page][:3])
    status = app_status()
    expected = {navigator.session: {"navigate": 15}, reader.session: {"navigate": 1, "read": 15}}
    for session, calls in expected.items():
        record = session_record(status, session)
        check(name, f"the app counted {calls} on that client's session and nothing else",
              record and record["calls"] == calls, record and record["calls"])
    for helper in (navigator, reader):
        helper.stop()


def assertion_lines():
    # Another process's assertion name can hold bytes that are not UTF-8 (seen 2027-01-01), so decode leniently.
    output = subprocess.run(["pmset", "-g", "assertions"], capture_output=True, text=True, errors="replace").stdout
    return [line for line in output.splitlines() if "(Offstage)" in line and "named:" in line]


def scenario_activity():
    name = "activity"
    helper = Helper()
    helper.handshake()
    time.sleep(0.5)
    check(name, "no Offstage assertion while idle", not assertion_lines(), assertion_lines())

    stop = threading.Event()
    samples = []

    def sample():
        while not stop.is_set():
            samples.append(assertion_lines())

    sampler = threading.Thread(target=sample)
    sampler.start()
    burst = 6000
    for index in range(burst):
        helper.send({"jsonrpc": "2.0", "id": 1000 + index, "method": "tools/call",
                     "params": {"name": "read", "arguments": {}}})
    last = helper.wait_for_response(1000 + burst - 1, timeout=60)
    stop.set()
    sampler.join()
    during = [s for s in samples if s]
    check(name, "a burst of calls was answered", last is not None)
    check(name, "pmset shows an Offstage assertion while calls are in flight", len(during) > 0,
          f"{len(during)} of {len(samples)} samples; {during[0][0].strip() if during else ''}")
    time.sleep(0.5)
    check(name, "the assertion is gone once the calls end", not assertion_lines(), assertion_lines())
    helper.stop()


def scenario_peer_check():
    name = "peer-check"
    before = (app_status() or {}).get("refusals", 0)
    unsigned = Path(os.environ["OFFSTAGE_UNSIGNED"]) if "OFFSTAGE_UNSIGNED" in os.environ else None
    if unsigned is None or not unsigned.exists():
        check(name, "an unsigned build of the helper is available", False, "set OFFSTAGE_UNSIGNED")
        return
    copy = SCRATCH / "unsigned-offstage-mcp"
    shutil.copy2(unsigned, copy)
    signature = subprocess.run(["codesign", "-dv", str(copy)], capture_output=True, text=True).stderr
    check(name, "the stand-in is a same-user binary without a team signature", "TeamIdentifier=not set" in signature)

    check(name, "the signed helper lists sessions", app_status() is not None)
    check(name, "an unsigned same-user binary cannot list sessions", app_status(copy) is None)

    intruder = Helper(binary=copy)
    intruder.process.stdin.write(b'{"jsonrpc":"2.0","id":1,"method":"tools/list"}\n')
    intruder.process.stdin.flush()
    time.sleep(3)
    check(name, "the unsigned relay got no answer", intruder.lines == [])
    intruder.stop()
    status = app_status()
    check(name, "the unsigned relay never became a session", session_record(status, intruder.session) is None)
    check(name, "the refusals were counted", status["refusals"] > before, f"{before} -> {status['refusals']}")
    check(name, "the refusal was logged", "refused peer pid" in app_log(2))

    identity = os.environ.get("OFFSTAGE_CODESIGN_IDENTITY")
    if identity:
        wrong = SCRATCH / "wrong-identifier-offstage-mcp"
        shutil.copy2(HELPER, wrong)
        # The pre-rename placeholder helper id: a stale helper must not be let in.
        subprocess.run(["codesign", "-f", "-s", identity, "--identifier", "local.offstage.Offstage.mcp", str(wrong)],
                       check=True, capture_output=True)
        check(name, "a same-team binary with the old placeholder helper identifier is refused", app_status(wrong) is None)


def scenario_crash_recovery():
    name = "crash-recovery"
    helper = Helper()
    helper.handshake()
    check(name, "calls work before the crash", helper.list_tools() == V1_TOOLS)
    helper_pid = helper.process.pid

    # First crash: the app has run past launchd's 10 s throttle, so it comes back at once.
    first_pid = app_status()["appPID"]
    time.sleep(max(0, 11 - elapsed_seconds(first_pid)))
    retryable = kill_and_measure(name, helper, first_pid, "app had run over 10 s")
    second_pid = app_status()["appPID"]
    check(name, "the app was relaunched under a new pid", second_pid != first_pid, f"{first_pid} -> {second_pid}")

    # Second crash straight away: the new app ran under 10 s, so launchd holds its relaunch back
    # and the helper has to wait it out.
    retryable += kill_and_measure(name, helper, second_pid, "app had run under 10 s", expect_throttle=True)

    check(name, "the helper never exited and kept its pid", helper.process.poll() is None and helper.process.pid == helper_pid)
    record = session_record(app_status(), helper.session)
    check(name, "the new app saw the session reattach (it had no memory of it)", record and record["attachCount"] == 1
          and "attach reattach session " + helper.session in app_log(3), record)
    unsolicited = [raw for _, raw in helper.lines if json.loads(raw).get("id") == 1 and b"protocolVersion" in raw]
    check(name, "the replayed initialize answer was not forwarded to Claude", len(unsolicited) == 1, len(unsolicited))
    # ofs-faf.31: the retryable errors are replies the helper makes itself; the trace records each as h2c, so
    # `rg -- '-32050'` on the trace finds them.
    helper_made = [json.loads(line) for line in helper.trace_lines("h2c")]
    check(name, "the trace records each retryable reply the helper made, as h2c",
          len(helper_made) == retryable and all(reply["error"]["code"] == RETRYABLE_CODE for reply in helper_made)
          and str(RETRYABLE_CODE).encode() in helper.trace_path.read_bytes(),
          f"{len(helper_made)} h2c lines, {retryable} retryable errors seen")
    helper.stop()


def elapsed_seconds(pid):
    """Seconds since a process started, from ps's [[dd-]hh:]mm:ss."""
    etime = subprocess.run(["ps", "-o", "etime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    days, _, clock = etime.rpartition("-")
    seconds = 0
    for part in clock.split(":"):
        seconds = seconds * 60 + int(part)
    return seconds + (int(days) * 86400 if days else 0)


def kill_and_measure(name, helper, app_pid, label, expect_throttle=False):
    os.kill(app_pid, signal.SIGKILL)
    started = time.monotonic()
    gone = wait_until(lambda: not process_exists(app_pid), timeout=3, interval=0.001)
    errors = []
    success_after = None
    while time.monotonic() - started < 40:
        reply = helper.call("read", timeout=45)
        if reply and "error" in reply:
            errors.append(reply["error"])
        elif reply and "result" in reply:
            success_after = time.monotonic() - started
            break
        time.sleep(0.25)
    check(name, f"the app was killed ({label})", gone)
    check(name, f"calls made while the app was away got a retryable error ({label})",
          errors and all(e["code"] == RETRYABLE_CODE and e["data"]["retryable"] for e in errors),
          f"{len(errors)} errors; first: {errors[0]['message'] if errors else None}")
    check(name, f"the next call after relaunch succeeded without a new initialize ({label})", success_after is not None,
          f"{success_after:.1f} s after the kill, {len(errors)} retryable errors in between" if success_after else "never")
    if expect_throttle:
        check(name, "the helper waited out launchd's relaunch throttle (about 10 s)",
              success_after is not None and 5 < success_after < 20, f"{success_after}")
    return len(errors)


def app_pid_from_launchd():
    """The app's pid from launchd, or None when it is not running. Never talks to the app, so it
    cannot start it."""
    output = subprocess.run(["launchctl", "print", f"gui/{os.getuid()}/{LABEL}"], capture_output=True, text=True).stdout
    match = re.search(r"^\s*pid = (\d+)", output, re.MULTILINE)
    return int(match.group(1)) if match else None


def scenario_quit_standdown():
    """ofs-gck: a Quit with two helpers attached keeps the app down for 30 s, and the next call
    starts it on demand. `--dev-quit` stands in for the menubar item (same NSApp.terminate path)."""
    name = "quit-standdown"
    helpers = [Helper(), Helper()]
    for helper in helpers:
        helper.handshake()
    app_pid = app_status()["appPID"]
    attached = len([s for s in app_status()["sessions"] if s["state"] == "attached"])
    check(name, "the app has at least two attached helpers", attached >= 2, attached)

    quit_result = subprocess.run([str(HELPER), "--dev-quit"], capture_output=True, text=True, timeout=45)
    check(name, "--dev-quit was accepted", quit_result.returncode == 0 and '"quitting":true' in quit_result.stdout.replace(" ", ""),
          quit_result.stdout.strip() or quit_result.stderr.strip())
    check(name, "the app exited", wait_until(lambda: not process_exists(app_pid), timeout=10, interval=0.05))

    time.sleep(30)  # no tool calls, no status queries: either would start the app on demand
    check(name, "the app is still down after 30 s", app_pid_from_launchd() is None and not process_exists(app_pid),
          f"launchd pid {app_pid_from_launchd()}")
    check(name, "both helpers are still running", all(h.process.poll() is None for h in helpers))

    for index, helper in enumerate(helpers):
        reply = helper.call("read", timeout=60)
        check(name, f"helper {index + 1}: the next call succeeds", reply is not None and "result" in reply,
              json.dumps(reply)[:200] if reply else "no reply")
    new_pid = app_pid_from_launchd()
    check(name, "the app was started on demand under a new pid", new_pid is not None and new_pid != app_pid, f"{app_pid} -> {new_pid}")
    for helper in helpers:
        helper.stop()


COOKIE_NAME = "ofs_e2e_persist"
WARM_SECONDS = 5  # how long the app runs before cookie-quit sets its cookie
# Where WebKit keeps the app's persistent stores (WKWebsiteDataStore(forIdentifier:)), by identifier.
STORE_FOLDERS = [Path.home() / "Library/WebKit" / IDENTIFIERS["bundleIdentifier"] / "WebsiteDataStore",
                 Path.home() / "Library/Caches" / IDENTIFIERS["bundleIdentifier"] / "WebKit/WebsiteDataStore"]


def dev_session_hook(session, *arguments):
    """Runs `offstage-mcp --dev-store <uuid>` or `--dev-end-session` for `session` (the helper names
    it by CLAUDE_CODE_SESSION_ID). Returns the app's JSON answer, or {"error": ...}."""
    result = subprocess.run([str(HELPER), *arguments], capture_output=True, text=True, timeout=60,
                            env=clean_environment(session, SCRATCH))
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"exit {result.returncode}: {result.stderr.strip()}"}
    return json.loads(result.stdout)


def dev_forget_profile_store(session):
    """Runs `offstage-mcp --dev-forget-profile-store` for `session`: the app ends the session and removes its profile's
    entry from profile-stores.json (ofs-5mq.2). Returns the store's identifier, for `delete_store` once the app has quit,
    None when the profile had no entry, or {"error": ...} as the app answered. Never print the identifier."""
    answer = dev_session_hook(session, "--dev-forget-profile-store")
    if "error" in answer:
        return answer
    return answer.get("store") if answer.get("forgot") else None


def helper_events(helper):
    """The event names in a helper's OFFSTAGE_MCP_HELPER_LOG, in order."""
    if not helper.log_path.exists():
        return []
    return [json.loads(line).get("event") for line in helper.log_path.read_text().splitlines() if line.strip()]


def dev_quit_and_wait(timeout=10):
    """Quits the app through --dev-quit (the menubar's NSApp.terminate path). Returns (answer, exited)."""
    app_pid = app_pid_from_launchd()
    result = subprocess.run([str(HELPER), "--dev-quit"], capture_output=True, text=True, timeout=45)
    answer = result.stdout.strip() or result.stderr.strip()
    exited = app_pid is None or wait_until(lambda: not process_exists(app_pid), timeout=timeout, interval=0.02)
    return answer, exited


def timed_quit(*arguments, timeout=10):
    """Runs a quit hook (`--dev-quit`, or `--dev-quit-reason <argument>`, which makes the app send
    itself the quit Apple Event of a logout, restart or shutdown; ofs-285.11) and waits for the app
    to exit. Returns (answer, exited, seconds from the answer to the exit, or None)."""
    app_pid = app_pid_from_launchd()
    result = subprocess.run([str(HELPER), *arguments], capture_output=True, text=True, timeout=45)
    answered = time.monotonic()
    answer = result.stdout.strip() or result.stderr.strip()
    exited = app_pid is None or wait_until(lambda: not process_exists(app_pid), timeout=timeout, interval=0.002)
    return answer, exited, (round(time.monotonic() - answered, 3) if exited and app_pid else None)


def store_folders(store):
    """The folders WebKit made for `store`, matched without regard to case: WebKit names them in
    lower case, the dev hook answers in upper case, and a volume can be case-sensitive."""
    found = []
    for root in STORE_FOLDERS:
        entries = os.listdir(root) if root.is_dir() else []
        found += [root / entry for entry in entries if entry.lower() == store.lower()]
    return found


def delete_store(store):
    """Removes a store this scenario created, while the app is not running."""
    for folder in store_folders(store):
        shutil.rmtree(folder, ignore_errors=True)


def networking_pids():
    """The pids of the app's WebKit networking processes, from `offstage-mcp status --json`."""
    report = status_report(windows=False) or {}
    return [p["pid"] for p in report.get("app", {}).get("shared_processes", []) if p.get("role") == "networking"]


# The cookie-quit variants (ofs-1t4.22). Each sets a 30-day cookie on a fresh persistent store, quits
# the app at once and reads the cookie back after launchd starts the app again. They differ in what
# can write the cookie before the quit, and so in what the quit's log line must say.
COOKIE_QUIT_VARIANTS = {
    # A keeper session holds a page, so the hard unload cannot end the network process, whose exit
    # would write the jar on its own. Only the unload's flush can save the cookie, and the quit
    # then has nothing left to write.
    "unload-keeps-network": {"keeper": True, "end": True,
                             "quit_line": r"nothing-to-write: 0 persistent stores in \d+ ms \(1 up to date\)"},
    # No keeper: the hard unload ends the network process. The quit must not flush the store again
    # (that would start a new network process to write a jar already on disk).
    "unload-ends-network": {"keeper": False, "end": True,
                            "quit_line": r"nothing-to-write: 0 persistent stores in \d+ ms \(1 up to date\)"},
    # No unload: the writer's page is still open at the quit, so only the quit's flush can save it.
    "no-unload": {"keeper": False, "end": False,
                  "quit_line": r"flushed: 1 persistent store in \d+ ms"},
    # ofs-285.10: no unload either, but the quit is a SIGTERM to the launchd job (`launchctl kill`, as
    # scripts/lib/app-process.zsh and so bundle.zsh stop the app), with a helper attached through it. The app must
    # write the store before it exits and say no goodbye: the helper sees the link drop and reconnects. By name only
    # (OFFSTAGE_COOKIE_QUIT_VARIANTS=sigterm): the default list and the quit-reason scenario leave it out.
    "sigterm": {"keeper": False, "end": False, "quit": "sigterm", "by_name_only": True,
                "quit_line": r"flushed: 1 persistent store in \d+ ms"},
    # ofs-9q7: the logout order. loginwindow SIGKILLs WebKit's Networking process before it sends Offstage the quit
    # event, so the quit's flush has no process to write the jar. Here the app's one networking process (the pid
    # `status --json` lists, checked alive just before) is killed `kill_network_after` seconds after the set-cookie
    # page's load returned, then the app quits with the page still open: only the change flush, which writes each change
    # about 60 ms after it, can have saved the cookie. With no network process running the quit asks no flush and says
    # so (ofs-e1k).
    "network-killed": {"keeper": False, "end": False, "kill_network_after": 0.15,
                       "quit_line": r"no-network-process: 1 persistent store in \d+ ms, nothing written: .*"},
}
NETWORK_KILL_AGE_BOUND_S = 0.25  # ofs-9q7's target: the cookie is younger than this when its network process is killed
SIGTERM_AGE_BOUND_S = 0.5  # the acceptance: the cookie is younger than this when launchctl has sent the SIGTERM
SIGTERM_EXIT_BOUND_S = 1.0  # from launchctl returning to the pid gone; the app's own backstop is 4 s
SIGTERM_LINE = ("SIGTERM received: writing the stores, then exiting; no goodbye, so attached helpers reconnect and "
                "launchd starts the app on demand")
SIGTERM_HANDLED = re.compile(r"SIGTERM handled in (\d+) ms: terminating")
GOODBYE_LINES = ("telling attached helpers goodbye", "goodbye sent")  # what the app logs when it says goodbye


def sigterm_quit(timeout=10):
    """Stops the app as scripts/lib/app-process.zsh does: `launchctl kill SIGTERM` to its launchd job, then waits for the
    pid to go. Returns (answer, exited, facts); facts["signaled_at"] is time.monotonic() when launchctl returned, so the
    signal had gone out by then, and facts["accepted"] says whether launchctl succeeded."""
    app_pid = app_pid_from_launchd()
    if app_pid is None:
        return "no app pid from launchd before the SIGTERM", False, {"accepted": False}
    result = subprocess.run(["launchctl", "kill", "SIGTERM", f"gui/{os.getuid()}/{LABEL}"], capture_output=True, text=True,
                            timeout=30)
    signaled = time.monotonic()
    exited = wait_until(lambda: not process_exists(app_pid), timeout=timeout, interval=0.002)
    answer = f"launchctl kill SIGTERM to pid {app_pid}: exit {result.returncode} {result.stderr.strip()}".strip()
    return answer, exited, {"accepted": result.returncode == 0, "signaled_at": signaled,
                            "exit_after_signal_s": round(time.monotonic() - signaled, 3) if exited else None}


def events_after(events, name):
    """The events after the first `name`, or [] when there is none."""
    return events[events.index(name) + 1:] if name in events else []


def cookie_quit_run(variant, report, quit=None, bystander=False, quit_label="--dev-quit was accepted",
                    before_quit=None, before_write=None):
    """Plays one cookie-quit variant against the running bundle. `report(check, passed, detail)` gets
    each check; the facts of the run come back as a dict (for spike 7, which records
    them). Quits the app twice and deletes the store at the end.

    `quit` makes the first quit and returns (answer, exited, facts); the default is --dev-quit, and
    `quit_label` names the check that it was accepted (facts["accepted"], when the quit gives it,
    decides that check instead of the answer's "quitting":true).
    `bystander` keeps one more helper attached through that quit, with no tool call, so the run
    can check that it got the app's goodbye (facts["bystander_log"] is its event log).

    The `sigterm` variant (ofs-285.10) quits with `sigterm_quit` and always keeps the bystander, which
    must get no goodbye and must reconnect; it also checks the cookie's age when the signal went out,
    the exit's speed, and the app's SIGTERM, terminate and goodbye log lines.

    `before_quit()` (default None: nothing) is called right before every quit the run makes, whichever function makes it:
    the first, and the one in the cleanup that deletes the store (the harness passes `ctx.app_will_quit`, which reads the
    app's counters while the process that is about to end still holds them; ofs-5mq.15). `before_write(session)` (default
    None) is called with the writer's Claude session id after the writer's store is set and before its page sets the
    cookie, on the app process that will write it; it returns the app's JSON answer, and an {"error": ...} fails a check
    (the harness stubs the cookie flush there with `dev_spi_disable`, so the run must fail). The facts get its answer
    as facts["before_write"]. Neither is used by test-mcp-relay.zsh or spike 7."""
    spec = COOKIE_QUIT_VARIANTS[variant]
    sigterm = spec.get("quit") == "sigterm"
    if quit is None and sigterm:
        quit, quit_label = sigterm_quit, "launchctl kill SIGTERM was accepted"
    quit = quit or (lambda: (*dev_quit_and_wait(), {}))
    bystander = bystander or sigterm
    sys.path.insert(0, str(ROOT / "harness/suites"))
    import skeleton  # the fixture server helper and its origin

    skeleton.ensure_fixture_server()
    store = str(uuid.uuid4()).upper()
    value = uuid.uuid4().hex[:16]
    facts = {"variant": variant, "keeper": spec["keeper"], "end": spec["end"], "store": store}
    helpers = []
    watcher = None

    def helper():
        started = Helper()
        helpers.append(started)
        started.handshake()
        return started

    def warm_up():
        # Let the app finish launching first: in 2 of 3 runs started within a second of launch, a
        # build without the flush still kept the cookie, so such a run could not tell them apart.
        launched = app_pid_from_launchd()
        if launched:
            time.sleep(max(0, WARM_SECONDS - elapsed_seconds(launched)))

    try:
        if spec["keeper"]:
            keeper = helper()
            kept = skeleton.Reply(keeper.call("navigate", {"url": f"{skeleton.ORIGIN}/nav-target.html"}, timeout=60))
            report("a keeper session holds a page, so the hard unload keeps the network process", not kept.is_error, kept.text[:200])
        writer = helper()  # without a keeper, this starts the app
        warm_up()
        if bystander:  # attached now, while the app runs; never in `helpers`, so it stays attached
            watcher = Helper()
            watcher.handshake()
        answer = dev_session_hook(writer.session, "--dev-store", store)
        if "dev hooks are disabled" in answer.get("error", ""):
            report("the bundle is dev-signed (the store and end hooks need it)", False, answer["error"])
            return facts
        report("the writer's browser will use a fresh persistent store", answer.get("store") == store, answer)
        if before_write is not None:
            prepared = before_write(writer.session)
            facts["before_write"] = prepared
            report("the pre-write hook was accepted by the app", isinstance(prepared, dict) and "error" not in prepared, prepared)
        set_url = f"{skeleton.ORIGIN}/api/set-cookie?name={COOKIE_NAME}&value={value}&max_age=2592000"
        page = skeleton.Reply(writer.call("navigate", {"url": set_url}, timeout=60))
        set_at = time.monotonic()
        report("the writer's page set a 30-day cookie", not page.is_error, page.text[:200])

        if spec.get("kill_network_after") is not None:
            pids = networking_pids()
            report("the app runs exactly one networking process", len(pids) == 1, pids)
            if len(pids) != 1:
                return facts
            pid = pids[0]
            time.sleep(max(0.0, set_at + spec["kill_network_after"] - time.monotonic()))
            # Only the pid the app's own status listed, still alive; never a process found by name.
            killed = process_exists(pid)
            if killed:
                os.kill(pid, signal.SIGKILL)
            killed_at = time.monotonic()
            facts["age_at_network_kill_s"] = round(killed_at - set_at, 3)
            gone = killed and wait_until(lambda: not process_exists(pid), timeout=5, interval=0.002)
            facts["network_gone_after_s"] = round(time.monotonic() - killed_at, 3) if gone else None
            report(f"the app's networking process {pid} was SIGKILLed with the cookie under {NETWORK_KILL_AGE_BOUND_S} s old "
                   "(from the set-cookie page's load returning to the kill)",
                   killed and facts["age_at_network_kill_s"] < NETWORK_KILL_AGE_BOUND_S, f"cookie {facts['age_at_network_kill_s']} s old")
            report("the networking process was gone within 5 s", gone, f"{facts['network_gone_after_s']} s")
            app = app_pid_from_launchd()
            report("the app outlived its networking process", app is not None and process_exists(app), f"app pid {app}")

        if spec["end"]:
            before = networking_pids()
            ended = dev_session_hook(writer.session, "--dev-end-session")
            report("the writer's session was ended with a hard unload", ended.get("ended") is True, ended)
            if spec["keeper"]:
                alive = [pid for pid in before if process_exists(pid)]
                facts["network_process_kept"] = bool(before) and alive == before
                report("the hard unload kept the network process (the keeper's page needs it)",
                       facts["network_process_kept"], f"before {before}, alive after {alive}")
            else:
                facts["network_process_kept"] = not wait_until(
                    lambda: before and not any(process_exists(pid) for pid in before), timeout=0.5)
                report("the hard unload ended the network process (nothing else was loaded)",
                       before and not facts["network_process_kept"], f"networking pids before the unload: {before}")
        for started in helpers:  # no helper of ours is attached at the quit, so none stands down
            started.stop()
        app_pid = app_pid_from_launchd()
        log_start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 60))
        quit_line_start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 5))  # the line is written by the quit
        if before_quit is not None:
            before_quit()
        quit_answer, exited, quit_facts = quit()
        accepted = quit_facts.pop("accepted", None)
        signaled_at = quit_facts.pop("signaled_at", None)
        facts.update(quit_facts)
        facts["age_at_quit_s"] = round(time.monotonic() - set_at, 2)
        if signaled_at is not None:
            facts["age_at_signal_s"] = round(signaled_at - set_at, 3)
        report(quit_label, '"quitting":true' in quit_answer.replace(" ", "") if accepted is None else accepted, quit_answer)
        report("the app exited", exited)
        if sigterm:
            age = facts.get("age_at_signal_s")
            report(f"the SIGTERM went out with the cookie under {SIGTERM_AGE_BOUND_S} s old (from the set-cookie page's load to launchctl returning)",
                   age is not None and age < SIGTERM_AGE_BOUND_S, f"cookie {age} s old")
            seconds = facts.get("exit_after_signal_s")
            report(f"the app exited within {SIGTERM_EXIT_BOUND_S} s of the SIGTERM", seconds is not None and seconds < SIGTERM_EXIT_BOUND_S,
                   f"{seconds} s")
        report("the quit came inside the network process's 2 s write delay, so the cookie existed only in memory unless Offstage wrote it",
               facts["age_at_quit_s"] < 1.9, f"cookie {facts['age_at_quit_s']:.2f} s old when the app was gone")
        if watcher and sigterm:
            lost = wait_until(lambda: "link-lost" in helper_events(watcher), timeout=5, interval=0.05)
            events = helper_events(watcher)
            report("the helper attached through the SIGTERM got no goodbye: it saw the link drop instead",
                   lost and "app-quit-by-user" not in events, events)
        elif watcher:
            goodbye = wait_until(lambda: "app-quit-by-user" in helper_events(watcher), timeout=5, interval=0.05)
            report("the helper attached at the quit got the app's goodbye and stood down", goodbye, helper_events(watcher))

        # The quit's log line exists once the app is gone, so it is read in the background (the same line, the same 20 s
        # allowance) while the relaunch and the reader's calls run. launchd starts the job at most once every 10 s,
        # counted from its last start, so the relaunch waits out only what is left of that since the app started (it has
        # already run WARM_SECONDS and the write): the overlap hides at most that wait and the reader's calls.
        found = []
        quit_line = re.compile(rf"Offstage\[{app_pid}:.*stores written before quit: (.*)$", re.MULTILINE)
        log_reader = threading.Thread(target=lambda: wait_until(
            lambda: found.extend(quit_line.findall(app_log(start=quit_line_start, message_contains="stores written before quit")))
            or found, timeout=20, interval=0.25), daemon=True)
        log_reader.start()
        reader = helper()  # launchd starts the app on demand
        new_pid = app_pid_from_launchd()
        report("the app was started again under a new pid", new_pid is not None and new_pid != app_pid, f"{app_pid} -> {new_pid}")
        answer = dev_session_hook(reader.session, "--dev-store", store)
        report("the reader's browser uses the same store", answer.get("store") == store, answer)
        opened = skeleton.Reply(reader.call("navigate", {"url": f"{skeleton.ORIGIN}/api/cookies"}, timeout=60))
        report("the reader loaded /api/cookies", not opened.is_error, opened.text[:200])
        read = skeleton.ReadReply(reader.call("read", {"mode": "text"}, timeout=60))
        facts["kept"] = not read.is_error and COOKIE_NAME in read.body and value in read.body
        report("after the relaunch the store still holds the cookie the page set just before the quit",
               facts["kept"], f"the server saw: {read.body.strip()[:200]!r}")

        # The 20 s allowance plus one slow `log show` (`app_log` allows each read 120 s): a slow read is waited for, as
        # when the check read the log in line, and one still running after that is reported as such, not as a missing line.
        log_reader.join(timeout=150)
        facts["quit_log"] = found[0] if found else None
        still_reading = log_reader.is_alive() and not found
        report("the quit's log line says what it wrote", bool(found) and re.fullmatch(spec["quit_line"], found[0]) is not None,
               "the log reading was still running after 150 s, so the line could not be checked" if still_reading
               else f"expected /{spec['quit_line']}/, got {facts['quit_log']!r}")
        if sigterm:
            requests, lines = terminate_lines(app_pid, log_start)
            handled = [int(m[1]) for m in (SIGTERM_HANDLED.search(line) for line in lines) if m]
            facts["terminate_requests"] = requests
            facts["sigterm_handled_ms"] = handled
            report("the app logged the SIGTERM", any(SIGTERM_LINE in line for line in lines),
                   [line for line in lines if "SIGTERM" in line][:4])
            report("the SIGTERM path wrote the stores and asked to terminate within the 2.5 s flush budget, before its backstop",
                   len(handled) == 1 and handled[0] < 2500 and not any("has not exited" in line for line in lines), handled)
            report("exactly one terminate request, the SIGTERM path's own, answered at once",
                   [r[2:] for r in requests] == [("prepared", "terminate now", "asked by the SIGTERM handler")], requests)
            report("the app said no goodbye", not any(text in line for line in lines for text in GOODBYE_LINES),
                   [line for line in lines if "goodbye" in line and SIGTERM_LINE not in line][:4])
        if watcher and sigterm:
            # The helper reconnects at once, so launchd starts the app again (after its 10 s minimum runtime): as before.
            reconnected = wait_until(lambda: "connected" in events_after(helper_events(watcher), "link-lost"), timeout=30, interval=0.1)
            facts["bystander_log"] = helper_events(watcher)
            report("the helper reconnected to the relaunched app (a SIGTERM is not the user quitting)", reconnected, facts["bystander_log"])
        elif watcher:
            events = helper_events(watcher)
            after = events[events.index("app-quit-by-user") + 1:] if "app-quit-by-user" in events else events
            facts["bystander_log"] = events
            report("the helper that stood down never reconnected, so it could not start the app again", "connected" not in after, events)
        return facts
    finally:
        for started in helpers + ([watcher] if watcher else []):
            started.stop()
        # The app holds the store until it quits; quit it, then delete the store.
        if before_quit is not None:
            before_quit()
        _, exited = dev_quit_and_wait()
        if exited:
            delete_store(store)
        facts["store_deleted"] = exited and not store_folders(store)
        report("the run's store was deleted", facts["store_deleted"], f"store {store}")


def scenario_cookie_quit():
    """ofs-1t4.22: a persistent cookie set moments before a quit is there after the relaunch.

    On macOS 27.3 the network process writes a cookie change about 2 s after it happens, and a quit
    inside that window discards it (spike 7, "Just-set cookie loss"). Each variant in
    `COOKIE_QUIT_VARIANTS` sets the cookie on a fresh store (`--dev-store`), quits through
    `--dev-quit` well inside that window, and after launchd starts the app again a reader on the
    same store must get the cookie back from /api/cookies. The app's log must show what the quit
    wrote: nothing after an unload (whose flush wrote the store), one store with the page still
    open. OFFSTAGE_COOKIE_QUIT_VARIANTS (comma-separated) picks variants; default all but the
    by-name-only ones (`sigterm`, ofs-285.10, which quits with `launchctl kill SIGTERM` instead of
    `--dev-quit`). `network-killed` (ofs-9q7) SIGKILLs the app's networking process 0.15 s after the
    cookie is set, as loginwindow does before it quits Offstage at a logout, so only the change flush
    can have written it. Needs a dev-signed bundle (the hooks refuse otherwise)."""
    default = [name for name, spec in COOKIE_QUIT_VARIANTS.items() if not spec.get("by_name_only")]
    selected = [v for v in os.environ.get("OFFSTAGE_COOKIE_QUIT_VARIANTS", "").split(",") if v] or default
    for variant in selected:
        facts = cookie_quit_run(variant, lambda name, passed, detail="": check(f"cookie-quit/{variant}", name, passed, detail))
        if COOKIE_QUIT_VARIANTS[variant].get("quit") == "sigterm":
            summary = {k: facts.get(k) for k in ("age_at_signal_s", "exit_after_signal_s", "age_at_quit_s", "quit_log",
                                                 "sigterm_handled_ms", "kept")}
            print(json.dumps({"scenario": f"cookie-quit/{variant}", "facts": summary}), flush=True)
        if COOKIE_QUIT_VARIANTS[variant].get("kill_network_after") is not None:
            summary = {k: facts.get(k) for k in ("age_at_network_kill_s", "network_gone_after_s", "age_at_quit_s", "quit_log", "kept")}
            print(json.dumps({"scenario": f"cookie-quit/{variant}", "facts": summary}), flush=True)


# The quit-reason variants (ofs-285.11): how the quit is made, and whether it must end the app on
# its first terminate request. `--dev-quit-reason` makes the app send itself the quit Apple Event a
# logout, restart or shutdown sends (the Apple Event Manager hands it to AppKit's quit handler
# inside the send); the context says where that runs, which decides whether the main queue can
# drain during the quit's wait (expected `main_queue`).
QUIT_REASON_VARIANTS = {
    # A logout with the reason where AppKit reads it (an attribute), sent from a main-queue block:
    # the hardest case, where nothing that needs the main queue can finish during the wait.
    "logout": {"argument": "logout", "first": True, "origin": "system logout ('logo') (attribute)", "main_queue": "not drained"},
    "shutdown": {"argument": "shutdown", "first": True, "origin": "system shutdown ('shut') (attribute)", "main_queue": "not drained"},
    # From a run-loop block, as AppKit dispatches loginwindow's event from its event loop: the main
    # queue drains during the wait, so main-actor work runs inside the terminate request.
    "really-logout:run-loop": {"argument": "really-logout:run-loop", "first": True,
                               "origin": "system really-logout ('rlgo') (attribute)", "main_queue": "drained"},
    # The reason as a parameter, as AERegistry.h describes it (AppKit then announces no power-off).
    "restart:parameter": {"argument": "restart:parameter", "first": True,
                          "origin": "system restart ('rest') (parameter)", "main_queue": "not drained"},
    # Controls: a quit event with no reason (AppleScript's quit), and --dev-quit (the menubar's
    # Quit). Both must keep the menubar path: cancel, goodbye and flush, then a second request.
    "none": {"argument": "none", "first": False},
    "menubar": {"argument": None, "first": False},
}
QUIT_EXIT_BOUND_S = 1.0  # from the hook's answer to the exit; the hook waits 100 ms before it sends


def terminate_lines(app_pid, log_start):
    """The app's terminate log for one pid: (request lines, all lines) from `log show`."""
    text = app_log(start=log_start)
    lines = [line for line in text.splitlines() if f"Offstage[{app_pid}:" in line]
    # (number, origin, phase, decision, delivery or None)
    requests = [re.search(r"terminate request (\d+): origin (.*), phase (\S+): ([^;]*)(?:; (.*))?$", line) for line in lines]
    return [m.groups() for m in requests if m], lines


def quit_reason_run(name, report):
    """One quit-reason variant: the no-unload cookie-quit run (the writer's page is still open, so
    only the quit's own flush can save the cookie), with a helper attached through the quit, made
    by `--dev-quit-reason` or `--dev-quit`. Returns the run's facts."""
    spec = QUIT_REASON_VARIANTS[name]
    quitting = {}

    def quit():
        quitting["app_pid"] = app_pid_from_launchd()
        quitting["log_start"] = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 5))
        hook = ["--dev-quit"] if spec["argument"] is None else ["--dev-quit-reason", spec["argument"]]
        answer, exited, seconds = timed_quit(*hook)
        return answer, exited, {"exit_after_answer_s": seconds}

    label = "--dev-quit was accepted" if spec["argument"] is None else f"--dev-quit-reason {spec['argument']} was accepted"
    facts = cookie_quit_run("no-unload", report, quit=quit, bystander=True, quit_label=label)
    app_pid, log_start = quitting.get("app_pid"), quitting.get("log_start")
    if not app_pid:
        report("the run got as far as the quit", False, "no app pid at the quit")
        return facts
    requests, lines = terminate_lines(app_pid, log_start)
    facts["terminate_requests"] = requests
    # AppKit's own reading of the event, recorded but not checked: it is AppKit's behavior. The
    # terminate line notes how long before the request it came (`; power-off announced N ms before`).
    facts["power_off_announced"] = any("NSWorkspace announced" in line for line in lines)
    ages = [re.search(r"power-off announced (\d+) ms before", r[4] or "") for r in requests]
    facts["power_off_age_ms"] = [int(m[1]) for m in ages if m]
    seconds = facts.get("exit_after_answer_s")
    if spec["first"]:
        report("the app ended on its first terminate request: exactly one, not canceled", len(requests) == 1 and
               requests[0][3] == "goodbye and flush, then terminate now", requests)
        report("the request was classified from the event's reason", bool(requests) and requests[0][1] == spec["origin"],
               f"expected {spec['origin']!r}, got {requests[0][1] if requests else None!r}")
        answered = [re.search(r"quit answered on the first request in (\d+) ms \((.*); main queue (.*) during the wait\)", line) for line in lines]
        answered = [m.groups() for m in answered if m]
        facts["answered"] = answered
        report("the goodbye and the flush finished inside the request, within the 2.5 s budget",
               len(answered) == 1 and int(answered[0][0]) < 2500 and answered[0][1] == "goodbye sent", answered)
        report(f"the main queue was {spec['main_queue']} during the wait, as the send's context predicts",
               bool(answered) and answered[0][2] == spec["main_queue"], answered)
        report("no second request: the menubar path's re-terminate never ran", not any("quit prepared: terminating" in line for line in lines))
    else:
        report("the menubar path ran: the first request canceled and prepared, the second terminated",
               [r[2:4] for r in requests] == [("running", "cancel, prepare, ask again"), ("prepared", "terminate now")]
               and all(r[1] == "user" for r in requests), requests)
        report("the menubar path said goodbye and wrote the stores before the second request",
               any("quit prepared: terminating" in line for line in lines) and any("goodbye sent" in line for line in lines))
    report(f"the app exited within {QUIT_EXIT_BOUND_S} s of the hook's answer", seconds is not None and seconds < QUIT_EXIT_BOUND_S,
           f"{seconds} s")
    return facts


def scenario_quit_reason():
    """ofs-285.11: a logout, restart or shutdown ends the app on the first terminate request and
    keeps a cookie set just before; the menubar Quit keeps its cancel, goodbye, flush and second
    request. Each variant in `QUIT_REASON_VARIANTS` plays the no-unload cookie-quit run with a
    helper attached through the quit, so the goodbye is checked too. Needs a dev-signed bundle.
    OFFSTAGE_QUIT_REASONS (comma-separated) picks variants; default all, about 30 s each."""
    selected = [v for v in os.environ.get("OFFSTAGE_QUIT_REASONS", "").split(",") if v] or list(QUIT_REASON_VARIANTS)
    for name in selected:
        facts = quit_reason_run(name, lambda check_name, passed, detail="": check(f"quit-reason/{name}", check_name, passed, detail))
        summary = {k: facts.get(k) for k in ("exit_after_answer_s", "age_at_quit_s", "quit_log", "answered", "power_off_announced",
                                             "power_off_age_ms", "kept")}
        print(json.dumps({"scenario": f"quit-reason/{name}", "facts": summary}), flush=True)


# The hard-unload variants (ofs-vhe.28). Each ends a session the way `/clear` does (`--dev-end-session`:
# `unload(.terminateProcesses)`, then the record is forgotten) and watches the WebContent pids the app
# reported for it. `other` adds a second session that stays: on its own non-persistent store, as the
# product's sessions are today, or on the same persistent store, the only case where WebKit could put
# both sessions' pages in one WebContent process (it never shares one across data stores).
HARD_UNLOAD_VARIANTS = {
    "alone": {"query": "nav-target.html", "dialog": False, "other": None},
    # The page holds a confirm, so its process is blocked in the dialog when the unload comes.
    "held-dialog": {"query": "dialog-tool.html?ask=confirm", "dialog": True, "other": None},
    "other-session": {"query": "nav-target.html", "dialog": False, "other": "ephemeral"},
    "same-store": {"query": "nav-target.html", "dialog": False, "other": "same-store"},
}
HARD_UNLOAD_BOUND_S = 5.0  # the acceptance: the ended session's WebContent pid is gone within this
# The bound that tells the explicit termination from WebKit's own reap of a released page, which in
# the app came about 1.03 s after the end hook (before ofs-vhe.28, when the old kill was a no-op). The
# termination measured 23-37 ms in every run.
HARD_UNLOAD_TERMINATION_BOUND_S = 0.5
HARD_UNLOAD_LINE = re.compile(r"hard unload of session (\S+): (.*)$")


def hard_unload_lines(app_pid, log_start):
    """The app's hard-unload log lines (category `unload`) since `log_start`, as (session, summary)."""
    lines = [line for line in app_log(start=log_start).splitlines() if f"Offstage[{app_pid}:" in line]
    return [m.groups() for m in (HARD_UNLOAD_LINE.search(line) for line in lines) if m]


def ended_pids(summary):
    """The pids a hard-unload summary says were ended ("ended WebContent pid 1, 2"), sorted."""
    match = re.match(r"ended WebContent pid ([\d, ]+)", summary)
    return sorted(int(pid) for pid in match.group(1).split(",")) if match else []


def check_termination(report, label, pids, gone_after, app_pid, log_start):
    """Checks that the hard unload ended `pids` itself: gone within `HARD_UNLOAD_TERMINATION_BOUND_S`,
    and the app's log line names exactly them. Either fails if the unload fell back to the release
    (or the kill became a no-op again), even when WebKit then reaps the process within 5 s."""
    report(f"{label} is gone within {HARD_UNLOAD_TERMINATION_BOUND_S} s, before WebKit's own reap of a released page (about 1 s)",
           gone_after is not None and gone_after < HARD_UNLOAD_TERMINATION_BOUND_S, f"pids {pids}: {gone_after} s")
    found = []
    wait_until(lambda: found.extend(s for _, s in hard_unload_lines(app_pid, log_start) if ended_pids(s) == sorted(pids)) or found,
               timeout=20, interval=1)
    report(f"the app's log says the hard unload ended {label} through WebKit's termination", bool(found) and bool(pids),
           found[0] if found else [s for _, s in hard_unload_lines(app_pid, log_start)])
    return found[0] if found else None


def session_web_content_pids(session):
    """The WebContent pids `status --json` reports for the Claude session's browser, sorted."""
    report = status_report(windows=False) or {}
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == session), {})
    return sorted(p["pid"] for p in (record.get("browser") or {}).get("processes", []) if p.get("role") == "web-content")


def app_web_content_pids():
    """Every WebContent process macOS charges to the app (`footprint.responsible_processes`), sorted."""
    report = status_report(windows=False) or {}
    processes = report.get("app", {}).get("footprint", {}).get("responsible_processes", [])
    return sorted(p["pid"] for p in processes if "WebContent" in p.get("name", ""))


def is_web_content(pid):
    """True while `pid` is a running WebKit WebContent process (so a reused pid does not count)."""
    command = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True).stdout
    return "WebContent" in command


def seconds_until_gone(pids, start, bound=HARD_UNLOAD_BOUND_S):
    """Polls every 10 ms until none of `pids` is a WebContent process. Returns the seconds from
    `start` (a time.monotonic() value) to the poll that saw them gone, or None after `bound`."""
    while True:
        if not any(is_web_content(pid) for pid in pids):
            return round(time.monotonic() - start, 3)
        if time.monotonic() - start >= bound:
            return None
        time.sleep(0.01)


def hard_unload_run(variant, report):
    """One hard-unload variant against the running dev-signed bundle: the ended session's WebContent
    pids must be gone within `HARD_UNLOAD_BOUND_S` of the end hook being sent, and through WebKit's
    termination (`check_termination`: within `HARD_UNLOAD_TERMINATION_BOUND_S`, named by the app's
    unload log line), and a session that stays must keep its pids and its page. Uses one fresh persistent store (`--dev-store`), deleted at the end
    after the app quits; loopback fixture pages only. Returns the run's facts."""
    spec = HARD_UNLOAD_VARIANTS[variant]
    sys.path.insert(0, str(ROOT / "harness/suites"))
    sys.path.insert(0, str(ROOT / "harness/e2e"))
    import invariants
    import skeleton

    skeleton.ensure_fixture_server()
    store = str(uuid.uuid4()).upper()
    facts = {"variant": variant, "store": store}
    helpers = []
    ended = set()
    sampler = invariants.WindowSampler(probe_path())

    def helper():
        started = Helper()
        helpers.append(started)
        started.handshake()
        return started

    try:
        ender = helper()
        sampler.wait_for_first_sample()
        mark = sampler.mark()
        counters_before = invariants.read_counters(HELPER)
        answer = dev_session_hook(ender.session, "--dev-store", store)
        if "dev hooks are disabled" in answer.get("error", ""):
            report("the bundle is dev-signed (the store and end hooks need it)", False, answer["error"])
            return facts
        report("the ended session's browser uses a fresh persistent store", answer.get("store") == store, answer)
        stayer = None
        if spec["other"]:
            stayer = helper()
            if spec["other"] == "same-store":
                answer = dev_session_hook(stayer.session, "--dev-store", store)
                report("the session that stays uses the same persistent store", answer.get("store") == store, answer)
            page = skeleton.Reply(stayer.call("navigate", {"url": f"{skeleton.ORIGIN}/nav-target.html"}, timeout=60))
            report("the session that stays loaded its page", not page.is_error and page.title == skeleton.TARGET_TITLE, page.text[:200])

        page = skeleton.Reply(ender.call("navigate", {"url": f"{skeleton.ORIGIN}/{spec['query']}"}, timeout=60))
        if spec["dialog"]:
            report("the page holds a confirm (the navigate is blocked by it)",
                   page.is_error and page.outcome.startswith("blocked: a confirm (dialog "), page.text[:200])
        else:
            report("the session to end loaded its page", not page.is_error and page.title == skeleton.TARGET_TITLE, page.text[:200])

        ender_pids = session_web_content_pids(ender.session)
        stayer_pids = session_web_content_pids(stayer.session) if stayer else []
        shared = sorted(set(ender_pids) & set(stayer_pids))
        facts.update(ender_pids=ender_pids, stayer_pids=stayer_pids, shared_pids=shared, app_pids_before=app_web_content_pids())
        report("the app reports the session's WebContent pid, and it is a running WebContent process",
               bool(ender_pids) and all(is_web_content(pid) for pid in ender_pids), ender_pids)
        if stayer:
            report("the app reports the staying session's WebContent pid", bool(stayer_pids) and all(is_web_content(pid) for pid in stayer_pids),
                   stayer_pids)
            print(json.dumps({"scenario": f"hard-unload/{variant}", "info": "whether WebKit put both sessions' pages in one process",
                              "shared": bool(shared), "ender_pids": ender_pids, "stayer_pids": stayer_pids}), flush=True)

        app_pid = app_pid_from_launchd()
        log_start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 5))
        sent = time.monotonic()
        answer = dev_session_hook(ender.session, "--dev-end-session")
        answered = time.monotonic()
        ended.add(ender.session)
        report("the session was ended with a hard unload", answer.get("ended") is True, answer)
        facts["hook_answer_s"] = round(answered - sent, 3)
        doomed = [pid for pid in ender_pids if pid not in shared]
        facts["gone_after_s"] = seconds_until_gone(doomed, sent) if doomed else None
        report(f"the ended session's WebContent process is gone within {HARD_UNLOAD_BOUND_S:.0f} s of the end hook",
               bool(doomed) and facts["gone_after_s"] is not None,
               f"pids {doomed}: gone {facts['gone_after_s']} s after the hook was sent (its answer took {facts['hook_answer_s']} s)")
        facts["unload_log"] = check_termination(report, "the ended session's WebContent process", doomed, facts["gone_after_s"],
                                                app_pid, log_start)

        if stayer:
            time.sleep(1)  # time enough for a wrongly ended process to be gone
            alive = [pid for pid in stayer_pids if is_web_content(pid)]
            report("the staying session's WebContent process survived the other session's hard unload",
                   alive == stayer_pids and bool(stayer_pids), f"before {stayer_pids}, alive {alive}")
            report("the staying session still reports the same process", session_web_content_pids(stayer.session) == stayer_pids,
                   session_web_content_pids(stayer.session))
            read = skeleton.ReadReply(stayer.call("read", {"mode": "text"}, timeout=60))
            report("the staying session's page still answers a read", not read.is_error and skeleton.TARGET_TITLE in read.text,
                   read.text[:200])
            sent = time.monotonic()
            answer = dev_session_hook(stayer.session, "--dev-end-session")
            ended.add(stayer.session)
            report("the staying session was then ended too", answer.get("ended") is True, answer)
            facts["stayer_gone_after_s"] = seconds_until_gone(stayer_pids, sent)
            report(f"its WebContent process is gone within {HARD_UNLOAD_BOUND_S:.0f} s as well",
                   facts["stayer_gone_after_s"] is not None, f"pids {stayer_pids}: {facts['stayer_gone_after_s']} s")
            facts["stayer_unload_log"] = check_termination(report, "the second session's WebContent process", stayer_pids,
                                                           facts["stayer_gone_after_s"], app_pid, log_start)

        facts["app_pids_after"] = app_web_content_pids()
        report("no WebContent process this run's sessions used is left running",
               not any(pid in facts["app_pids_after"] for pid in ender_pids + stayer_pids),
               f"before {facts['app_pids_before']}, after {facts['app_pids_after']}")
        time.sleep(invariants.SETTLE_SECONDS)
        findings = {f.name: f for f in invariants.evaluate(counters_before, invariants.read_counters(HELPER), sampler.since(mark))}
        for finding, label in (("never-active", "0 activations"), ("no-window-on-display", "no Offstage window on screen")):
            report(f"{label} (invariant {finding})", findings[finding].status == "ok", findings[finding].detail or findings[finding].status)
        return facts
    finally:
        sampler.stop()
        for started in helpers:
            started.stop()
        for started in helpers:
            if started.session not in ended:
                dev_session_hook(started.session, "--dev-end-session")
        # The app holds the store until it quits; quit it, then delete the store.
        _, exited = dev_quit_and_wait()
        if exited:
            delete_store(store)
        facts["store_deleted"] = exited and not store_folders(store)
        report("the run's store was deleted", facts["store_deleted"], f"store {store}")


def scenario_hard_unload():
    """ofs-vhe.28: ending a session (`--dev-end-session`: `unload(.terminateProcesses)`, as `close` does too)
    ends its page's WebContent process within 5 s, and never one that still serves another session's page.
    `HARD_UNLOAD_VARIANTS` covers a session alone, one whose page holds a confirm, and one ended beside a
    session that stays, on its own store or on the same one. OFFSTAGE_HARD_UNLOAD_VARIANTS
    (comma-separated) picks variants; default all, about 10 s each. Needs a dev-signed bundle."""
    selected = [v for v in os.environ.get("OFFSTAGE_HARD_UNLOAD_VARIANTS", "").split(",") if v] or list(HARD_UNLOAD_VARIANTS)
    for variant in selected:
        facts = hard_unload_run(variant, lambda name, passed, detail="": check(f"hard-unload/{variant}", name, passed, detail))
        print(json.dumps({"scenario": f"hard-unload/{variant}", "facts": facts}), flush=True)


MARKER_PAGE = ROOT / "harness/fixtures/pages/marker.html"
MARKER_TITLE = "Fixture marker"  # the page's <title>


def marker_color():
    """The marker page's color as "rgb(r, g, b)", read from its offstage-marker meta tag (the one
    place it is defined; offstage-capture-check's unit tests hold the check to the same value)."""
    found = re.search(r'<meta name="offstage-marker" content="(\d+),(\d+),(\d+)">', MARKER_PAGE.read_text())
    return f"rgb({found[1]}, {found[2]}, {found[3]})" if found else None


def hold_live(seconds):
    """Holds a live-hosted session open for a person to look at and for offstage-capture-check (the
    M1 exit's invisibility check): starts a helper session, switches it live, opens the marker page
    (harness/fixtures/pages/marker.html, one color and no text), prints the session id, the marker
    color and the app's window list, waits, then switches back to hidden and closes. Run it through
    scripts/hold-live.zsh, which holds build/offstage-app.lock for the whole run.

    The capture check is only as sensitive as the marker page is sure to be showing: with no marker
    on screen every capture is marker-free. So the hold stops (exit 1) unless navigate answered
    without an error with the marker page's url and title, the status report taken afterward shows
    the session hosted live, and the app lists an ordered-in live host window. It prints
    "hold-live: page loaded: Fixture marker" and the live host window ids, which must appear among
    the check's "capture window" lines.

    Idle tier 1 (ofs-3jg.4, ofs-3jg.5) would send the page back to hidden 60 s after the last call, so the hold first
    gives the session idle timeouts longer than the hold (`--dev-idle`); it stops if the app runs an idle clock and
    refuses them."""
    sys.path.insert(0, str(ROOT / "harness/suites"))
    import skeleton  # the fixture server helper and page urls

    marker = marker_color()
    if marker is None:
        print(f"hold-live: no offstage-marker meta tag in {MARKER_PAGE}", flush=True)
        return 1

    skeleton.ensure_fixture_server()
    helper = Helper()
    try:
        helper.handshake()
        opened = helper.call("tabs", {"action": "new"}, timeout=60)
        longer = min(int(seconds) + 600, 86400)
        held_off = dev_idle(helper.session, f"{longer},{longer},{longer}")
        if "idle" not in held_off:
            before = status_report()
            record = next((s for s in (before or {}).get("sessions", []) if s["claude_session_id"] == helper.session), None)
            if record is None or "idle" in record:
                print(f"hold-live: could not hold off idle tier 1 for the hold: {held_off}", flush=True)
                return 1
        app_pid = app_pid_from_launchd()
        baseline = listed_windows(app_pid)["count"] if app_pid else None
        switched = dev_hosting(helper.session, "live")
        if switched.get("hosting") != "live":
            print(f"hold-live: could not switch live: {switched}", flush=True)
            return 1
        url = f"{skeleton.ORIGIN}/{MARKER_PAGE.name}"
        page = skeleton.Reply(helper.call("navigate", {"url": url}, timeout=60))
        if page.is_error or page.url != url or page.title != MARKER_TITLE:
            print(f"hold-live: the marker page did not load: error={page.is_error}, url {page.url!r} (wanted {url!r}), "
                  f"title {page.title!r} (wanted {MARKER_TITLE!r}); reply: {page.text[:300]!r}", flush=True)
            return 1
        report = status_report()
        hosting = next(((s.get("browser") or {}).get("hosting") for s in report["sessions"]
                        if s["claude_session_id"] == helper.session), None) if report else None
        if hosting != "live":
            print(f"hold-live: after navigating, the status report shows hosting {hosting!r}, not 'live'"
                  + ("" if report else " (status --json got no answer)"), flush=True)
            return 1
        app_windows = report["app"].get("windows") or []
        live_hosts = [w["number"] for w in app_windows if "HostWindow" in w.get("class", "") and w.get("is_visible")]
        if not live_hosts:
            print(f"hold-live: the app lists no ordered-in live host window (class HostWindow): "
                  f"{[(w.get('number'), w.get('class'), w.get('is_visible')) for w in app_windows]}", flush=True)
            return 1
        record = session_record(app_status(), helper.session)
        windows = listed_windows(app_pid)
        print(f"hold-live: page loaded: {page.title} ({page.url})", flush=True)
        print(f"hold-live: live host window {', '.join(str(n) for n in live_hosts)} "
              "(each must appear in a 'capture window' line of offstage-capture-check)", flush=True)
        print(f"hold-live: marker color {marker} ({MARKER_PAGE.relative_to(ROOT)})", flush=True)
        print(json.dumps({"session": helper.session, "app_pid": app_pid, "url": url, "marker": marker,
                          "hosting": hosting, "live_host_windows": live_hosts,
                          "tabs": len((record or {}).get("tabs", [])), "windows_before_live": baseline,
                          "listed_windows": windows, "seconds": seconds}), flush=True)
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            time.sleep(min(30, max(deadline - time.monotonic(), 0)))
            print(f"hold-live: {max(int(deadline - time.monotonic()), 0)} s left, session {helper.session}", flush=True)
        return 0
    finally:
        print(f"hold-live: back to hidden: {dev_hosting(helper.session, 'hidden')}", flush=True)
        helper.stop()


SESSION_NAME_DESCRIPTION = ("A short name for this browser session, shown in the Offstage menu. Set it on your first "
                            "call; set it again only to rename the session. Subagents leave it unset.")
MENU_DEADLINE = 1.0  # seconds from sending a navigate with session_name to the menu row showing it


def menu_rows():
    """The status menu's session rows as the app holds them now (`app.menu_sessions` of
    `status --json`), read without opening the menu; [] when the app did not answer."""
    report = status_report(windows=False) or {}
    return report.get("app", {}).get("menu_sessions") or []


def named_in_status(session):
    """The session's name in `status --json`, or None."""
    report = status_report(windows=False) or {}
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == session), {})
    return record.get("session_name")


def profile_in_status(session):
    """The session's profile in `status --json`, or None."""
    report = status_report(windows=False) or {}
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == session), {})
    return record.get("profile")


def shown_profile(profile):
    """A profile's name as the menu shows it (ofs-4jv): a folder profile's name without its id suffix (`site` of
    `site~3f9a2c1d5e6b`); a name that holds no `~` after its first character as it is."""
    cut = str(profile).find("~") if profile else -1
    return profile[:cut] if cut > 0 else profile


def unnamed_title(helper):
    """An unnamed session's row title (ofs-4jv): its project folder's name. The helper's scratch folder is named after its
    session, so no other row reads the same and no id suffix is added."""
    return helper.session


def row_tooltip(helper):
    """A row's tooltip: the project folder, the 6-character id and the profile as a person reads it (the folder's own
    profile, ofs-5mq.1, without its id suffix, ofs-4jv)."""
    return f"{helper.session} · {helper.session[:6]} · {shown_profile(profile_in_status(helper.session))}"


def navigate_and_watch_menu(helper, arguments, title):
    """Sends navigate without waiting, polls the menu until a row titled `title` shows, then
    waits for the reply. Returns (reply, seconds from the send to the poll that saw the row, or None)."""
    helper._next_id += 1
    request_id = helper._next_id
    sent = time.monotonic()
    helper.send({"jsonrpc": "2.0", "id": request_id, "method": "tools/call",
                 "params": {"name": "navigate", "arguments": arguments}})
    seen = None
    while time.monotonic() - sent < 5:
        if any(row.get("title") == title for row in menu_rows()):
            seen = round(time.monotonic() - sent, 3)
            break
        time.sleep(0.05)
    return helper.wait_for_response(request_id, timeout=60), seen


def scenario_session_names():
    """ofs-ml8.16: the agent names its browser session with navigate's session_name; the menu row
    shows only the name, names are unique ignoring case and spacing, and a refused name still loads
    the page. Two helpers against the fixture server; the menu is read through `status --json`
    (`app.menu_sessions`, the rows the status item holds), never opened. Activations and windows are
    checked as harness/e2e/invariants.py checks every e2e case. Names carry a random tag, because a
    detached session keeps its name for 24 h. Ending the sessions at the end (and the freed-name
    check) needs a dev-signed bundle."""
    name = "session-names"
    sys.path.insert(0, str(ROOT / "harness/suites"))
    sys.path.insert(0, str(ROOT / "harness/e2e"))
    import invariants
    import skeleton

    skeleton.ensure_fixture_server()
    page = f"{skeleton.ORIGIN}/nav-target.html"
    tag = uuid.uuid4().hex[:6]
    first, renamed, other = f"Docs {tag}", f"Docs research {tag}", f"Mail {tag}"
    # The renamed name in another case and spacing, with a soft hyphen and a zero-width joiner that look like nothing.
    clash = f"  docs\u00ad \n  RE\u200dSEARCH   {tag.upper()} "
    sampler = invariants.WindowSampler(probe_path())
    a, b = Helper(), Helper()
    try:
        for helper in (a, b):
            helper.handshake()
        sampler.wait_for_first_sample()
        mark = sampler.mark()
        before = invariants.read_counters(HELPER)

        listed = a.request("tools/list")
        tools = (listed or {}).get("result", {}).get("tools", [])
        navigate = next((tool for tool in tools if tool["name"] == "navigate"), {})
        parameter = navigate.get("inputSchema", {}).get("properties", {}).get("session_name", {})
        check(name, "tools/list still has the 20 v1 tools", [tool["name"] for tool in tools] == V1_TOOLS, len(tools))
        check(name, "navigate offers session_name with the agreed description",
              parameter.get("type") == "string" and parameter.get("description") == SESSION_NAME_DESCRIPTION, parameter)

        response, seen = navigate_and_watch_menu(a, {"url": page, "session_name": first}, first)
        reply = skeleton.Reply(response)
        check(name, "A: the page loaded and the reply says the session is named",
              not reply.is_error and reply.title == skeleton.TARGET_TITLE
              and f'Named this browser session "{first}" in the Offstage menu.' in reply.outcome, reply.text[:300])
        check(name, f"A: the menu row's title is the name within {MENU_DEADLINE:.0f} s of the call",
              seen is not None and seen <= MENU_DEADLINE, f"seen after {seen} s")
        check(name, "A: status --json reports the session name", named_in_status(a.session) == first, named_in_status(a.session))
        expected_tip = row_tooltip(a)
        row_ok = wait_until(lambda: any(r.get("title") == first and r.get("tool_tip") == expected_tip
                                        and r.get("subtitle") == skeleton.TARGET_TITLE for r in menu_rows()), timeout=3)
        check(name, "A: the row has the tab title beneath and folder · id · profile in its tooltip", row_ok,
              [r for r in menu_rows() if r.get("title") == first])

        response, seen = navigate_and_watch_menu(a, {"url": page, "session_name": renamed}, renamed)
        reply = skeleton.Reply(response)
        check(name, "A: a second name renames the session",
              not reply.is_error and f'Renamed this browser session from "{first}" to "{renamed}".' in reply.outcome, reply.text[:300])
        titles = [r.get("title") for r in menu_rows()]
        check(name, f"A: the menu shows the new name within {MENU_DEADLINE:.0f} s, and the old one is gone",
              seen is not None and seen <= MENU_DEADLINE and first not in titles, f"seen after {seen} s")

        reply = skeleton.Reply(b.call("navigate", {"url": page, "session_name": clash}, timeout=60))
        check(name, "B: asking for A's name in another case and spacing, with invisible characters, still loads the page",
              not reply.is_error and reply.title == skeleton.TARGET_TITLE and reply.url == page, reply.text[:300])
        check(name, "B: the reply says the name is in use and asks for a different one",
              "is already used by another Offstage session, so it was not applied" in reply.outcome
              and "Choose a different name and set session_name again." in reply.outcome, reply.outcome)
        check(name, "B: the name was not applied; A keeps it",
              named_in_status(b.session) is None and named_in_status(a.session) == renamed,
              {"a": named_in_status(a.session), "b": named_in_status(b.session)})
        rows = menu_rows()
        check(name, "the menu still shows one row with that name, and B keeps the old label",
              [r.get("title") for r in rows].count(renamed) == 1 and any(r.get("title") == unnamed_title(b) for r in rows),
              [r.get("title") for r in rows if tag in r.get("title", "") or b.session in r.get("title", "")])

        response, seen = navigate_and_watch_menu(b, {"url": page, "session_name": other}, other)
        reply = skeleton.Reply(response)
        check(name, "B: a different name is accepted and shows in the menu",
              not reply.is_error and f'Named this browser session "{other}"' in reply.outcome
              and seen is not None and seen <= MENU_DEADLINE, f"seen after {seen} s; {reply.outcome}")

        listing = skeleton.Reply(a.call("tabs", {"action": "list"}, timeout=30))
        check(name, "A: tabs list reports the session name", f'Session name: "{renamed}".' in listing.outcome, listing.outcome)

        time.sleep(invariants.SETTLE_SECONDS)
        after = invariants.read_counters(HELPER)
        findings = {f.name: f for f in invariants.evaluate(before, after, sampler.since(mark))}
        for finding, label in (("never-active", "0 activations"), ("no-window-on-display", "no Offstage window on screen")):
            result = findings[finding]
            check(name, f"{label} (invariant {finding})", result.status == "ok", result.detail or result.status)
        frontmost = findings["frontmost-unchanged"]
        print(json.dumps({"scenario": name, "info": "frontmost-unchanged (not judged: the person may switch apps)",
                          "status": frontmost.status, "detail": frontmost.detail}), flush=True)

        # A closed session frees its name. Needs the dev end-session hook (a dev-signed bundle).
        a.stop()
        ended = dev_session_hook(a.session, "--dev-end-session")
        if "dev hooks are disabled" in ended.get("error", ""):
            print(json.dumps({"scenario": name, "info": "not dev-signed: the freed-name check and the cleanup were skipped"}), flush=True)
            return
        check(name, "A's session was ended", ended.get("ended") is True, ended)
        reply = skeleton.Reply(b.call("navigate", {"url": page, "session_name": renamed.upper()}, timeout=60))
        check(name, "B: once A's session is closed, its name is free",
              f'Renamed this browser session from "{other}" to "{renamed.upper()}".' in reply.outcome, reply.outcome)
    finally:
        sampler.stop()
        for helper in (a, b):
            helper.stop()
        for helper in (a, b):  # no detached test session is left holding a name in the menu
            dev_session_hook(helper.session, "--dev-end-session")


# MARK: - Read-only (ofs-5uz.32)

READ_ONLY_DESCRIPTION = ("True makes this session read-only: pages load, writes (POST, PUT, PATCH, DELETE) are refused. "
                         "Only the person can turn it off.")


def read_only_in_status(session):
    """The session's `read_only` record in `status --json`, or None while it is off."""
    report = status_report(windows=False) or {}
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == session), {})
    return record.get("read_only")


def fixture_requests_since(origin, since_ms):
    """The fixture server's request starts since `since_ms` (epoch ms): [(method, path)], from `/api/open-requests`."""
    import urllib.request
    with urllib.request.urlopen(f"{origin}/api/open-requests?since={since_ms}", timeout=5) as answer:
        events = json.loads(answer.read()).get("events", [])
    return [(event.get("method"), event.get("path")) for event in events if event.get("d") == 1]


def scenario_read_only():
    """ofs-5uz.32: navigate's read_only turns the session read-only before read-only.html loads; status --json and the
    menu row (app.menu_sessions, never opened) show it; a click on the page's POST button is refused before it leaves,
    and the next reply reports the refusal (route, method, layer; the origin only in the page block); a GET navigation
    still loads; evaluate and read_only false are refused. The fixture server's own request log says no POST reached it.
    0 activations and no window on screen. The person's turn-off is a menu item, which this case does not open; the
    session is ended at the end (dev-signed bundle) so no read-only session is left in the menu. About 10 s."""
    name = "read-only"
    sys.path.insert(0, str(ROOT / "harness/suites"))
    sys.path.insert(0, str(ROOT / "harness/e2e"))
    import invariants
    import skeleton

    skeleton.ensure_fixture_server()
    page = f"{skeleton.ORIGIN}/read-only.html"
    sampler = invariants.WindowSampler(probe_path())
    helper = Helper()
    try:
        helper.handshake()
        sampler.wait_for_first_sample()
        mark = sampler.mark()
        before = invariants.read_counters(HELPER)
        since = int(time.time() * 1000)

        listed = helper.request("tools/list")
        tools = (listed or {}).get("result", {}).get("tools", [])
        navigate = next((tool for tool in tools if tool["name"] == "navigate"), {})
        parameter = navigate.get("inputSchema", {}).get("properties", {}).get("read_only", {})
        check(name, "tools/list keeps its tools; navigate offers read_only with the agreed description",
              [tool["name"] for tool in tools] == V1_TOOLS and parameter.get("type") == "boolean"
              and parameter.get("description") == READ_ONLY_DESCRIPTION, parameter)

        reply = skeleton.Reply(helper.call("navigate", {"url": page, "read_only": True}, timeout=60))
        check(name, "the page loaded read-only and the reply says so",
              not reply.is_error and reply.title == "Fixture read-only" and "This session is read-only now" in reply.outcome,
              reply.text[:400])
        record = read_only_in_status(helper.session) or {}
        check(name, "status --json reports read_only, turned on by the agent, with its layers",
              record.get("turned_on_by") == "agent" and "navigation-policy" in (record.get("layers") or [])
              and "page-wrapper" in (record.get("layers") or []), record)
        row_ok = wait_until(lambda: any((r.get("subtitle") or "").startswith("Read-only") for r in menu_rows()
                                        if helper.session[:6] in (r.get("title") or "")), timeout=3)
        check(name, "the menu row's subtitle starts with Read-only", row_ok,
              [r for r in menu_rows() if helper.session[:6] in (r.get("title") or "")])

        clicked = skeleton.Reply(helper.call("click", {"role": "button", "name": "Post", "exact": True}, timeout=60))
        notices = [line for line in clicked.text.splitlines() if line.startswith("read-only: ")]
        check(name, "the POST form's click is refused, and the reply reports it with its layer, the origin only in the block",
              any("refused a POST form submit" in line and "(page wrapper)" in line and "nothing was sent" in line for line in notices)
              and f"write target: {skeleton.ORIGIN}" in clicked.text.split("<untrusted-page-content>", 1)[-1], clicked.text[:600])

        moved = skeleton.Reply(helper.call("navigate", {"url": f"{skeleton.ORIGIN}/read-only-sink.html?route=e2e-get"}, timeout=60))
        check(name, "a GET navigation still loads", not moved.is_error and moved.title == "Fixture read-only sink", moved.text[:300])

        evaluated = skeleton.Reply(helper.call("evaluate", {"script": "return 1"}, timeout=30))
        check(name, "evaluate is refused while read-only",
              evaluated.is_error and "read-only refuses the agent's scripts" in evaluated.text, evaluated.text[:300])
        refused = skeleton.Reply(helper.call("navigate", {"url": page, "read_only": False}, timeout=30))
        check(name, "read_only false is refused, and read-only stays on",
              refused.is_error and "only turns read-only on, never off" in refused.text
              and read_only_in_status(helper.session) is not None, refused.text[:300])

        writes = [entry for entry in fixture_requests_since(skeleton.ORIGIN, since) if entry[0] not in ("GET", "HEAD")]
        check(name, "no write reached the fixture server", writes == [], writes)

        time.sleep(invariants.SETTLE_SECONDS)
        after = invariants.read_counters(HELPER)
        findings = {f.name: f for f in invariants.evaluate(before, after, sampler.since(mark))}
        for finding, label in (("never-active", "0 activations"), ("no-window-on-display", "no Offstage window on screen")):
            result = findings[finding]
            check(name, f"{label} (invariant {finding})", result.status == "ok", result.detail or result.status)
    finally:
        sampler.stop()
        helper.stop()
        ended = dev_session_hook(helper.session, "--dev-end-session")
        if "dev hooks are disabled" in ended.get("error", ""):
            print(json.dumps({"scenario": name, "info": "not dev-signed: the read-only session stays detached until it ages out"}), flush=True)


# MARK: - Profile selection (ofs-5mq.1)

STATE_FOLDER = Path.home() / "Library/Application Support/Offstage"
PROFILE_MAP = STATE_FOLDER / "profiles.json"


def expected_folder_profile(path):
    """The folder profile's name computed here independently of the app: the folder's name made readable,
    '~', and the first 12 hex digits of SHA-256 of the canonical path (case-folded on a case-insensitive
    volume). Only for ASCII paths, where Python's realpath matches the app's F_GETPATH spelling."""
    canonical = os.path.realpath(path)
    key = unicodedata.normalize("NFC", canonical)
    key = key.lower() if volume_ignores_case(canonical) else key
    readable = re.sub(r"[^a-z0-9._]+", "-", os.path.basename(canonical).lower()).strip("-._")[:40].strip("-._") or "folder"
    return f"{readable}~{hashlib.sha256(key.encode()).hexdigest()[:12]}"


def volume_ignores_case(path):
    """True when `path` (an existing folder whose name has a letter) is also found under its name in another case.
    Python has no PC_CASE_SENSITIVE, so this asks the file system directly."""
    head, tail = os.path.split(path)
    other = os.path.join(head, tail.swapcase())
    return other != path and os.path.exists(other) and os.path.samefile(other, path)


def write_profile_map(document):
    """Writes the app's profile map as the app would (0600, renamed into place)."""
    STATE_FOLDER.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = STATE_FOLDER / ".profiles.json.e2e-writing"
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        json.dump(document, handle)
    os.replace(temporary, PROFILE_MAP)


def profile_preview(helper_environment, cwd, *arguments):
    """`offstage-mcp profile --json` as the given helper environment and folder would see it."""
    result = subprocess.run([str(HELPER), "profile", "--json", *arguments], capture_output=True, text=True, timeout=60,
                            env=helper_environment, cwd=cwd)
    try:
        return result.returncode, json.loads(result.stdout)
    except json.JSONDecodeError:
        return result.returncode, {"error": result.stderr.strip()}


def scenario_profiles():
    """ofs-5mq.1: each session's profile is chosen when its helper attaches, from --profile, then OFFSTAGE_PROFILE,
    then the profile map, then the project folder's own profile; `status --json` reports profile and profile_source
    before any browser call. Covers both named steps and their precedence, folder profiles (a temp project folder,
    a same-named folder elsewhere, the same folder through a symlink and in another case), an invalid --profile
    (refused calls, stderr warning, no fall-through), `offstage-mcp profile`, a reattach with another profile that
    closes the old browser and says so once, and the map step. The map step writes the real state folder's
    profiles.json (the app has no state-folder override) after backing up any existing file, and restores it byte
    for byte (or removes it) afterward. Loopback fixture page only; ending the sessions needs a dev-signed bundle."""
    name = "profiles"
    sys.path.insert(0, str(ROOT / "harness/suites"))
    sys.path.insert(0, str(ROOT / "harness/e2e"))
    import invariants
    import skeleton

    skeleton.ensure_fixture_server()
    tag = uuid.uuid4().hex[:6]
    base = SCRATCH / f"profiles-{tag}"
    site = base / "one" / "Site"
    twin = base / "two" / "Site"
    for folder in (site, twin, base / "mapped" / "deep", base / "badmap"):
        folder.mkdir(parents=True, exist_ok=True)
    (base / "link").symlink_to(base / "one")
    helpers = []
    sampler = invariants.WindowSampler(probe_path())
    backup = PROFILE_MAP.read_bytes() if PROFILE_MAP.exists() else None
    backup_mode = PROFILE_MAP.stat().st_mode & 0o777 if backup is not None else None
    map_written = False

    def start(**options):
        helper = Helper(**options)
        helpers.append(helper)
        helper.handshake()
        return helper

    def session_status(helper):
        report = status_report(windows=False) or {}
        return next((s for s in report.get("sessions", []) if s.get("claude_session_id") == helper.session), {})

    try:
        sampler.wait_for_first_sample()
        mark = sampler.mark()
        before = invariants.read_counters(HELPER)

        flagged = start(arguments=["--profile", f"E2E-Flag-{tag}"])
        from_env = start(environment={"OFFSTAGE_PROFILE": f"e2e-env-{tag}"})
        both = start(arguments=[f"--profile=e2e-both-{tag}"], environment={"OFFSTAGE_PROFILE": f"e2e-env-{tag}"})
        folder = start(project=site)
        same_name = start(project=twin)
        through_link = start(project=base / "link" / "Site")
        other_case = start(project=base / "one" / "SITE")
        bad = start(arguments=["--profile", "not valid!"])
        empty = start(arguments=["--profile", ""], environment={"OFFSTAGE_PROFILE": ""}, project=site)

        facts = {h.session: session_status(h) for h in helpers}
        def fact(helper, key):
            return facts[helper.session].get(key)

        check(name, "--profile: the session's profile is the flag's value in lowercase, from flag, before any browser call",
              fact(flagged, "profile") == f"e2e-flag-{tag}" and fact(flagged, "profile_source") == "flag"
              and not fact(flagged, "browser") and not fact(flagged, "tabs"), facts[flagged.session])
        check(name, "OFFSTAGE_PROFILE: the session's profile is the variable's value, from env",
              fact(from_env, "profile") == f"e2e-env-{tag}" and fact(from_env, "profile_source") == "env", facts[from_env.session])
        check(name, "--profile wins over OFFSTAGE_PROFILE",
              fact(both, "profile") == f"e2e-both-{tag}" and fact(both, "profile_source") == "flag", facts[both.session])
        expected = expected_folder_profile(site)
        check(name, "neither: the project folder's own profile, <folder>~<12 hex of the canonical path's SHA-256>, from folder",
              fact(folder, "profile") == expected and fact(folder, "profile_source") == "folder",
              {"status": fact(folder, "profile"), "expected": expected})
        check(name, "an empty --profile and OFFSTAGE_PROFILE count as unset (the folder's profile)",
              fact(empty, "profile") == expected and fact(empty, "profile_source") == "folder", facts[empty.session])
        check(name, "another folder with the same name gets a different profile",
              fact(same_name, "profile") not in (None, expected) and str(fact(same_name, "profile")).startswith("site~")
              and fact(same_name, "profile") == expected_folder_profile(twin), fact(same_name, "profile"))
        check(name, "the same folder through a symlink gets the same profile", fact(through_link, "profile") == expected,
              fact(through_link, "profile"))
        case_sensitive = not volume_ignores_case(os.path.realpath(site))
        check(name, "the same folder in another case gets the same profile (this volume ignores case)" if not case_sensitive
              else "another case is another folder on this case-sensitive volume",
              (fact(other_case, "profile") == expected) != case_sensitive, fact(other_case, "profile"))
        check(name, "no profile name holds a full path",
              all(str(base) not in str(f.get("profile")) and "/" not in str(f.get("profile") or "") for f in facts.values()),
              [f.get("profile") for f in facts.values()])

        check(name, "an invalid --profile: no profile, source flag, and the problem names the value and the rule",
              fact(bad, "profile") is None and fact(bad, "profile_source") == "flag"
              and "the --profile value \"not valid!\"" in str(fact(bad, "profile_problem")), facts[bad.session])
        reply = skeleton.Reply(bad.call("tabs", {"action": "list"}, timeout=30))
        check(name, "an invalid --profile: the session's tool calls fail with that error and nothing falls through",
              reply.is_error and reply.outcome.startswith("Offstage could not choose a browser profile for this session, so it did nothing:"),
              reply.text[:300])

        # The row is titled by its folder (with the start of its id only when another row reads "Site" too) and its tooltip
        # names the folder profile as a person reads it, never its id suffix (ofs-4jv).
        wanted = f"Site · {folder.session[:6]} · {shown_profile(expected)}"

        def folder_row():
            return next((r for r in menu_rows() if r.get("claude_session_id") == folder.session), None) or {}

        shown = wait_until(lambda: folder_row().get("tool_tip") == wanted and str(folder_row().get("title") or "").startswith("Site")
                           and "~" not in f"{folder_row().get('title')}{folder_row().get('tool_tip')}", timeout=3, interval=0.1)
        check(name, "the menu row shows the folder and the folder profile without its id (read from status --json, the menu is never opened)",
              shown, folder_row())

        environment = clean_environment(folder.session, site)
        code, preview = profile_preview(environment, site)
        check(name, "offstage-mcp profile prints the same profile and step for the folder helper's environment",
              code == 0 and preview.get("profile") == expected and preview.get("source") == "folder" and preview.get("folder") == "Site",
              preview)
        code, preview = profile_preview(environment, site, "--profile", "-x")
        check(name, "offstage-mcp profile exits 1 and names the problem for an invalid value",
              code == 1 and preview.get("profile") is None and preview.get("source") == "flag" and preview.get("problem"), preview)

        # Reattach with another profile while a browser is open: it is closed and the next reply says so once.
        first = start(arguments=["--profile", f"e2e-a-{tag}"])
        page = skeleton.Reply(first.call("navigate", {"url": f"{skeleton.ORIGIN}/nav-target.html"}, timeout=60))
        check(name, "reattach: the first helper's browser loaded a page on profile a",
              not page.is_error and page.title == skeleton.TARGET_TITLE and profile_in_status(first.session) == f"e2e-a-{tag}", page.text[:200])
        first.stop()
        wait_until(lambda: session_status(first).get("state") == "detached", timeout=10, interval=0.2)
        second = start(session=first.session, environment={"OFFSTAGE_PROFILE": f"e2e-b-{tag}"})
        record = session_status(second)
        check(name, "reattach: the record now has profile b from env and no tabs, before any call",
              record.get("profile") == f"e2e-b-{tag}" and record.get("profile_source") == "env" and not record.get("tabs"), record)
        listing = skeleton.Reply(second.call("tabs", {"action": "list"}, timeout=30))
        notice = f'profile: Offstage closed this session\'s browser on profile "e2e-a-{tag}" because the session attached again with profile "e2e-b-{tag}"'
        outside_block = notice in listing.text and ("<untrusted" not in listing.text
                                                     or listing.text.index(notice) < listing.text.index("<untrusted"))
        check(name, "reattach: the next reply says the old browser was closed, in Offstage's own lines",
              not listing.is_error and outside_block, listing.text[:600])
        again = skeleton.Reply(second.call("tabs", {"action": "list"}, timeout=30))
        check(name, "reattach: the notice is said once", "profile: Offstage closed" not in again.text, again.text[:300])
        page = skeleton.Reply(second.call("navigate", {"url": f"{skeleton.ORIGIN}/nav-target.html"}, timeout=60))
        check(name, "reattach: the next page opens on profile b", not page.is_error and page.title == skeleton.TARGET_TITLE, page.text[:200])

        # The map step: the real state folder's profiles.json, backed up and restored.
        write_profile_map({"version": 1, "folders": {str(base / "mapped"): f"e2e-map-{tag}", str(base / "badmap"): "not valid!"}})
        map_written = True
        mapped = start(project=base / "mapped" / "deep")
        bad_map = start(project=base / "badmap")
        report = status_report(windows=False) or {}
        check(name, "map: a session under a mapped folder takes the entry's profile, from map",
              profile_in_status(mapped.session) == f"e2e-map-{tag}" and session_status(mapped).get("profile_source") == "map",
              session_status(mapped))
        check(name, "map: an entry naming an invalid profile refuses its folder's session (no fall-through to the folder profile)",
              session_status(bad_map).get("profile") is None and session_status(bad_map).get("profile_source") == "map"
              and "profile map" in str(session_status(bad_map).get("profile_problem")), session_status(bad_map))
        refusal = skeleton.Reply(bad_map.call("tabs", {"action": "list"}, timeout=30))
        check(name, "map: the refused session's calls fail quoting only the key's last component, never the full path",
              refusal.is_error and 'key "…/badmap"' in refusal.text and str(base) not in refusal.text, refusal.text[:400])
        check(name, "map: status --json reports the map loaded with 1 usable entry and 1 problem naming the full key",
              report.get("profile_map", {}).get("state") == "loaded" and report["profile_map"].get("entries") == 1
              and len(report["profile_map"].get("problems", [])) == 1
              and str(base / "badmap") in report["profile_map"]["problems"][0], report.get("profile_map"))

        time.sleep(invariants.SETTLE_SECONDS)
        findings = {f.name: f for f in invariants.evaluate(before, invariants.read_counters(HELPER), sampler.since(mark))}
        for finding, label in (("never-active", "0 activations"), ("no-window-on-display", "no Offstage window on screen")):
            check(name, f"{label} (invariant {finding})", findings[finding].status == "ok", findings[finding].detail or findings[finding].status)
    finally:
        sampler.stop()
        if map_written:
            if backup is None:
                PROFILE_MAP.unlink(missing_ok=True)
            else:
                PROFILE_MAP.write_bytes(backup)
                os.chmod(PROFILE_MAP, backup_mode)
            restored = (not PROFILE_MAP.exists()) if backup is None else PROFILE_MAP.read_bytes() == backup
            check(name, "the state folder's profiles.json is as it was before the run" + (" (absent)" if backup is None else " (byte for byte)"),
                  restored, str(PROFILE_MAP).replace(str(Path.home()), "~"))
        for helper in helpers:
            helper.stop()
        stderr = bad.process.stderr.read().decode(errors="replace") if "bad" in locals() else ""
        check(name, "an invalid --profile: the helper warned on stderr",
              'offstage-mcp: --profile "not valid!" is not a valid profile name' in stderr, stderr[:300])
        ended = set()
        for helper in helpers:
            if helper.session not in ended:
                ended.add(helper.session)
                dev_session_hook(helper.session, "--dev-end-session")


SCENARIOS = {
    "roundtrip": scenario_roundtrip,
    "exits": scenario_exits,
    "reattach": scenario_reattach,
    "concurrent": scenario_concurrent,
    "activity": scenario_activity,
    "peer-check": scenario_peer_check,
    "crash-recovery": scenario_crash_recovery,
    "quit-standdown": scenario_quit_standdown,
    "cookie-quit": scenario_cookie_quit,
    "quit-reason": scenario_quit_reason,
    "session-names": scenario_session_names,
    "read-only": scenario_read_only,
    "hard-unload": scenario_hard_unload,
    "profiles": scenario_profiles,
}

if __name__ == "__main__":
    if sys.argv[1:2] == ["hold-live"]:
        duration = int(sys.argv[sys.argv.index("--seconds") + 1]) if "--seconds" in sys.argv else 300
        if not os.environ.get("OFFSTAGE_APP_LOCK_HELD"):  # take the app lock for the whole hold
            os.execv("/bin/zsh", ["zsh", str(ROOT / "scripts/hold-live.zsh"), "--seconds", str(duration)])
        code = hold_live(duration)
        shutil.rmtree(SCRATCH, ignore_errors=True)
        sys.exit(code)
    selected = sys.argv[1:] or list(SCENARIOS)
    for scenario in selected:
        SCENARIOS[scenario]()
    shutil.rmtree(SCRATCH, ignore_errors=True)
    sys.exit(1 if failures else 0)
