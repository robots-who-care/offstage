"""The skeleton suite: Claude Code drives a hidden page through the real helper and app (M1).

Implemented: nav-url, nav-back, nav-forward, nav-reload (ofs-faf.16), read-text-corpus (ofs-faf.17),
reattach-same-id, and read-snapshot-fixture and read-snapshot-corpus (ofs-vhe.6).
"""

import atexit
import fcntl
import os
import re
import socket
import subprocess
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SERVE = ROOT / "harness/fixtures/serve.zsh"
CORPUS_SERVE = ROOT / "harness/corpus/serve.zsh"
ORIGIN = f"http://127.0.0.1:{os.environ.get('FIXTURE_PORT1', '18461')}"
TARGET_TITLE = "Fixture nav target"
STATES_TITLE = "Fixture control states"
STAMP_TITLE = "Fixture reload stamp"

SERVER_PID = ROOT / "build/harness/fixtures/server.pid"  # where serve.zsh keeps the fixture server's pid
CORPUS_PID = ROOT / "build/harness/corpus/server.pid"
START_LOCK = ROOT / "build/harness/fixtures/start.lock"

_fixtures_started_here = False
_corpus_started_here = False
_fixtures_pid = None  # the server this process saw running after its last --start, so later cases skip the script
_corpus_pid = None
_corpus_pages = None
_lock = threading.Lock()


def running(pid_file, known):
    """True when `known` is the pid in `pid_file` and that process is alive: the server a --start in this process saw
    is still the one serving."""
    try:
        pid = int(pid_file.read_text().strip())
        os.kill(pid, 0)
    except (OSError, ValueError):
        return False
    return pid == known


def pid_in(pid_file):
    try:
        return int(pid_file.read_text().strip())
    except (OSError, ValueError):
        return None


def start(script, timeout):
    """`<script> --start`, one at a time: within this process (the cases of a parallel group start together, and this
    module may be loaded twice, as a suite and as the module other suites import) and across processes, by a file lock."""
    START_LOCK.parent.mkdir(parents=True, exist_ok=True)
    with open(START_LOCK, "a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            return subprocess.run(["/bin/zsh", str(script), "--start"], capture_output=True, text=True, timeout=timeout)
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def ensure_fixture_server():
    """Starts the fixture server once, and stops it at exit only when this run started it. Once a start in this run has
    seen it serving, later calls only check that the same process still runs (serve.zsh's own check, which also restarts
    a server older than its pages, takes a tenth of a second per case)."""
    global _fixtures_started_here, _fixtures_pid
    with _lock:
        if _fixtures_pid is not None and running(SERVER_PID, _fixtures_pid):
            return
        result = start(SERVE, 30)
        if result.returncode != 0:
            raise RuntimeError(f"fixture server did not start: {result.stderr.strip()}")
        if "already running" not in result.stdout and not _fixtures_started_here:
            _fixtures_started_here = True
            atexit.register(lambda: subprocess.run(["/bin/zsh", str(SERVE), "--stop"], capture_output=True, timeout=30))
        _fixtures_pid = pid_in(SERVER_PID)


def ensure_corpus_server():
    """Starts the corpus replay server once, and stops it at exit only when this run started it.
    Returns the (id, url) of each of the five pages, as the app reaches them (<host>.localhost)."""
    global _corpus_started_here, _corpus_pid, _corpus_pages
    with _lock:
        if _corpus_pages is not None and _corpus_pid is not None and running(CORPUS_PID, _corpus_pid):
            return list(_corpus_pages)
        result = start(CORPUS_SERVE, 60)
        if result.returncode != 0:
            raise RuntimeError(f"corpus server did not start: {result.stderr.strip()}")
        if "already running" not in result.stdout and not _corpus_started_here:
            _corpus_started_here = True
            atexit.register(lambda: subprocess.run(["/bin/zsh", str(CORPUS_SERVE), "--stop"], capture_output=True, timeout=30))
        listing = subprocess.run(["/bin/zsh", str(CORPUS_SERVE), "--urls"], capture_output=True, text=True, timeout=30)
        pages = [line.split(" ", 1) for line in listing.stdout.splitlines() if line.strip()]
        if len(pages) != 5:
            raise RuntimeError(f"expected 5 corpus pages, got {pages}")
        _corpus_pages = [(page_id, url) for page_id, url in pages]
        _corpus_pid = pid_in(CORPUS_PID)
        return list(_corpus_pages)


class Reply:
    """A tool reply in the response contract's layout: outcome line, facts, untrusted block."""

    def __init__(self, response):
        result = (response or {}).get("result") or {}
        self.is_error = bool(result.get("isError"))
        content = result.get("content") or [{}]
        self.text = content[0].get("text", "")
        lines = self.text.splitlines()
        self.outcome = lines[0] if lines else ""
        self.facts = {line.split(": ", 1)[0]: line.split(": ", 1)[1] for line in lines[1:] if ": " in line and not line.startswith("<")}
        self.page_changed = {"true": True, "false": False}.get(self.facts.get("pageChanged"))
        self.url = self.facts.get("url")
        self.title = self.facts.get("title")


def navigate(ctx, helper, **arguments):
    return Reply(helper.call("navigate", arguments, timeout=60))


def expect_page(ctx, reply, url, title, page_changed):
    ctx.expect(not reply.is_error, f"navigate failed: {reply.text}")
    ctx.expect(reply.url == url, f"url {reply.url!r}, wanted {url!r}")
    ctx.expect(reply.title == title, f"title {reply.title!r}, wanted {title!r}")
    ctx.expect(reply.page_changed is page_changed, f"pageChanged {reply.page_changed!r}, wanted {page_changed!r}\n{reply.text}")


def unanswered_loopback_port():
    """A loopback port nothing listens on: the system hands out a free one, and the socket closes before use."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def nav_url(ctx):
    ensure_fixture_server()
    helper = ctx.helper()
    target = f"{ORIGIN}/nav-target.html"
    expect_page(ctx, navigate(ctx, helper, url=target), target, TARGET_TITLE, True)

    redirected = navigate(ctx, helper, url=f"{ORIGIN}/redirect?hops=2&to=/states.html")
    expect_page(ctx, redirected, f"{ORIGIN}/states.html", STATES_TITLE, True)
    ctx.expect("Followed 2 redirects." in redirected.outcome, f"the redirects were not reported: {redirected.outcome!r}")

    missing = navigate(ctx, helper, url=f"{ORIGIN}/no-such-page.html")
    ctx.expect(missing.is_error and "HTTP 404" in missing.text, f"a 404 was not reported as an error: {missing.text!r}")
    # Loopback only: a port nobody answers, never a made-up host name, so no name lookup leaves the machine (the
    # test network rule; the Swift navigation test does the same since commit 0fff4d1).
    nobody = f"http://127.0.0.1:{unanswered_loopback_port()}/nobody-answers"
    unreachable = navigate(ctx, helper, url=nobody)
    ctx.expect(unreachable.is_error and "the server refused the connection or is unreachable" in unreachable.text,
               f"a refused connection was not reported as an error: {unreachable.text!r}")
    refused = navigate(ctx, helper, url="file:///etc/hosts")
    ctx.expect(refused.is_error and "http and https" in refused.text, f"a file URL was not refused: {refused.text!r}")


def history_pair(ctx):
    """A helper that has visited nav-target, then states."""
    ensure_fixture_server()
    helper = ctx.helper()
    first, second = f"{ORIGIN}/nav-target.html", f"{ORIGIN}/states.html"
    expect_page(ctx, navigate(ctx, helper, url=first), first, TARGET_TITLE, True)
    expect_page(ctx, navigate(ctx, helper, url=second), second, STATES_TITLE, True)
    return helper, first, second


def nav_back(ctx):
    helper, first, _ = history_pair(ctx)
    expect_page(ctx, navigate(ctx, helper, action="back"), first, TARGET_TITLE, True)


def nav_forward(ctx):
    helper, first, second = history_pair(ctx)
    expect_page(ctx, navigate(ctx, helper, action="back"), first, TARGET_TITLE, True)
    expect_page(ctx, navigate(ctx, helper, action="forward"), second, STATES_TITLE, True)


def nav_reload(ctx):
    ensure_fixture_server()
    helper = ctx.helper()
    static, stamped = f"{ORIGIN}/nav-target.html", f"{ORIGIN}/reload-stamp.html"
    expect_page(ctx, navigate(ctx, helper, url=static), static, TARGET_TITLE, True)
    expect_page(ctx, navigate(ctx, helper, action="reload"), static, TARGET_TITLE, False)
    expect_page(ctx, navigate(ctx, helper, url=stamped), stamped, STAMP_TITLE, True)
    expect_page(ctx, navigate(ctx, helper, action="reload"), stamped, STAMP_TITLE, True)


INLINE_LIMIT = 8000  # ResponseContract.defaultSpillLimit
PREVIEW_LENGTH = 1000  # ResponseContract.previewLength
MARKER_OPEN, MARKER_CLOSE = "<untrusted-page-content>", "</untrusted-page-content>"


class ReadReply:
    """A read reply split the way the response contract writes it: Offstage's header lines, then one
    untrusted block holding url, title and the body (a preview when the text was spilled)."""

    def __init__(self, response):
        reply = Reply(response)
        self.is_error, self.text = reply.is_error, reply.text
        head, _, rest = self.text.partition(MARKER_OPEN + "\n")
        self.has_block = bool(rest)
        header_lines = head.splitlines()
        self.outcome = header_lines[0] if header_lines else ""
        self.facts = dict(line.split(": ", 1) for line in header_lines[1:] if ": " in line)
        block = rest.rpartition("\n" + MARKER_CLOSE)[0]
        lines = block.split("\n")[1:]  # the first line is the "came from the web" notice
        self.url = next((line[5:] for line in lines if line.startswith("url: ")), None)
        self.title = next((line[7:] for line in lines if line.startswith("title: ")), None)
        blank = lines.index("") if "" in lines else len(lines)
        self.body = "\n".join(lines[blank + 1:])


def spill_folder(session):
    return Path.home() / "Library/Application Support/Offstage/spill" / session


def check_spilled_read(ctx, page_id, reply, session):
    """The full text is in a 0600 file in the session's spill folder, and agrees with the reply."""
    path = Path(reply.facts["file"])
    ctx.expect(path.parent == spill_folder(session), f"{page_id}: spill file {path} is not in the session folder")
    ctx.expect(path.is_file(), f"{page_id}: spill file {path} does not exist")
    ctx.expect(oct(path.stat().st_mode & 0o777) == "0o600", f"{page_id}: spill file mode {oct(path.stat().st_mode & 0o777)}")
    full = path.read_text(encoding="utf-8")
    size = reply.facts.get("size", "")
    ctx.expect(size.startswith(f"{len(full)} characters, {path.stat().st_size} bytes"), f"{page_id}: size {size!r} vs file {len(full)} chars, {path.stat().st_size} bytes")
    ctx.expect(len(full) > INLINE_LIMIT, f"{page_id}: spilled a text of only {len(full)} characters")
    preview = reply.body.split("\n", 1)[1] if "\n" in reply.body else ""
    ctx.expect(len(preview) == PREVIEW_LENGTH and full.startswith(preview), f"{page_id}: the inline preview is not the file's first {PREVIEW_LENGTH} characters")
    return full


def read_text_corpus(ctx):
    """ofs-faf.17: read text on the 5 corpus pages returns title, URL and a capped summary inline,
    with the full text in the session spill folder, all under the untrusted label."""
    pages = ensure_corpus_server()
    helper = ctx.helper()
    for page_id, url in pages:
        opened = navigate(ctx, helper, url=url)
        ctx.expect(not opened.is_error, f"{page_id}: navigate failed: {opened.text}")
        reply = ReadReply(helper.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not reply.is_error, f"{page_id}: read failed: {reply.text[:300]}")
        ctx.expect(reply.outcome.startswith("Read the page as text"), f"{page_id}: outcome {reply.outcome!r}")
        ctx.expect(reply.has_block, f"{page_id}: no untrusted block")
        ctx.expect(reply.url == opened.url, f"{page_id}: url {reply.url!r}, navigate said {opened.url!r}")
        ctx.expect(reply.title and reply.title == opened.title, f"{page_id}: title {reply.title!r}, navigate said {opened.title!r}")
        ctx.expect(len(reply.text) < INLINE_LIMIT + 1500, f"{page_id}: {len(reply.text)} characters inline is not capped")
        if "file" in reply.facts:
            check_spilled_read(ctx, page_id, reply, helper.session)
        else:
            # A text within the inline limit comes back whole and needs no file (ResponseContract).
            ctx.expect("spilled" not in reply.facts, f"{page_id}: spilled without a file: {sorted(reply.facts)}")
            ctx.expect(200 < len(reply.body) <= INLINE_LIMIT, f"{page_id}: inline text of {len(reply.body)} characters")

    # Markdown mode (ofs-5uz.5) on the last corpus page: the same contract, with its line on link targets.
    markdown = ReadReply(helper.call("read", {"mode": "markdown"}, timeout=60))
    ctx.expect(not markdown.is_error and markdown.outcome == "Read the page as markdown." and markdown.has_block,
               f"read markdown failed: {markdown.text[:300]}")
    ctx.expect(markdown.facts.get("links", "").startswith("a relative target resolves against the url below"),
               f"read markdown has no line on link targets: {sorted(markdown.facts)}")
    bad = helper.call("read", {"mode": "nonsense"}, timeout=30)
    ctx.expect(Reply(bad).is_error and "mode must be" in Reply(bad).text, "a bad mode was not refused")


SNAPSHOT_TITLE = "Fixture snapshot"
REF = re.compile(r"\[ref=([^\]]+)\]")


def check_snapshot_file(ctx, label, reply, session):
    """The full snapshot is a 0600 file in the session's spill folder that the size line describes, with a header
    of '#' lines, and every ref listed inline appears there marked [in view]. Returns the file's text."""
    path = Path(reply.facts.get("file", ""))
    ctx.expect(path.parent == spill_folder(session) and path.name.startswith("read-snapshot-"), f"{label}: file {path}")
    ctx.expect(path.is_file() and oct(path.stat().st_mode & 0o777) == "0o600", f"{label}: {path} missing or not 0600")
    full = path.read_text(encoding="utf-8")
    size = reply.facts.get("size", "")
    ctx.expect(size == f"{len(full)} characters, {path.stat().st_size} bytes", f"{label}: size {size!r}")
    ctx.expect(full.startswith("# Offstage snapshot. Every line after this header came from the web"), f"{label}: no header")
    in_view = {match for line in full.splitlines() if "[in view]" in line for match in REF.findall(line)}
    listed = [REF.findall(line)[0] for line in reply.body.splitlines() if REF.findall(line)]
    ctx.expect(set(listed) <= in_view, f"{label}: inline refs not marked in view in the file: {sorted(set(listed) - in_view)[:5]}")
    ctx.expect(len(reply.text) <= INLINE_LIMIT, f"{label}: {len(reply.text)} characters inline, over {INLINE_LIMIT}")
    return full, listed


def read_snapshot(helper):
    return ReadReply(helper.call("read", {"mode": "snapshot"}, timeout=90))


def read_snapshot_fixture(ctx):
    """ofs-vhe.6: read snapshot on a fixture lists the elements in the viewport inline with refs, counts what it left
    out, saves every line to the session's spill folder, cuts a long list at the cap, and fails fast on a held dialog."""
    ensure_fixture_server()
    helper = ctx.helper()
    url = f"{ORIGIN}/snapshot.html"
    expect_page(ctx, navigate(ctx, helper, url=url), url, SNAPSHOT_TITLE, True)
    reply = read_snapshot(helper)
    ctx.expect(not reply.is_error, f"read failed: {reply.text[:400]}")
    ctx.expect(reply.outcome.startswith("Read the page as a snapshot: below are the ") and "1280x800 viewport" in reply.outcome,
               f"outcome {reply.outcome!r}")
    ctx.expect(reply.facts.get("omitted inline", "").startswith("2 interactive elements outside the viewport"),
               f"omitted {reply.facts.get('omitted inline')!r}")
    ctx.expect(reply.url == url and reply.title == SNAPSHOT_TITLE, f"block url/title {reply.url!r} {reply.title!r}")
    full, listed = check_snapshot_file(ctx, "fixture", reply, helper.session)
    body = reply.body.splitlines()
    for wanted in ('- link "Home" [ref=', '- button "Save" [ref=', '- checkbox "Agree" [ref=', '- textbox "Email" [ref=',
                   '- link "Caret" [ref=', '- tab "First tab" [ref=s'):
        ctx.expect(any(line.startswith(wanted) for line in body), f"inline lacks {wanted!r}: {body}")
    ctx.expect(any('"Inside frame"' in line and "[frame=1]" in line for line in body), f"the frame's button is not inline: {body}")
    ctx.expect(not any("Far below" in line for line in body), "an element 2,600 px down was listed inline")
    ctx.expect(not any(line.startswith("- heading") or line.startswith("- text:") for line in body), "a line without a ref was listed")
    ctx.expect(any('"Far below" [ref=' in line and "[in view]" not in line for line in full.splitlines()), "the file lacks the far button")
    ctx.expect("[name=script:content,extraction-empty]" in full, "the file does not say where the CSS-only name came from")
    ctx.expect("#   frame=1 same-origin: " + f"{ORIGIN}/snapshot-frame.html" in full, "the file does not list the frame")

    many = f"{ORIGIN}/snapshot.html?many=400"
    expect_page(ctx, navigate(ctx, helper, url=many), many, SNAPSHOT_TITLE, True)
    cut = read_snapshot(helper)
    ctx.expect(not cut.is_error, f"read failed: {cut.text[:400]}")
    _, kept = check_snapshot_file(ctx, "fixture many", cut, helper.session)
    note = cut.facts.get("cut", "")
    ctx.expect(note.startswith(f"only the first {len(kept)} of ") and note.endswith("every one is in the file"), f"cut {note!r}")

    held = navigate(ctx, helper, url=f"{ORIGIN}/dialog-tool.html?ask=confirm")
    ctx.expect(held.is_error and held.outcome.startswith("blocked: a confirm (dialog "), f"the confirm was not held: {held.text}")
    blocked = read_snapshot(helper)
    ctx.expect(blocked.is_error and blocked.outcome.startswith("blocked: a confirm (dialog "), f"read was not blocked: {blocked.text[:300]}")
    ctx.expect("file" not in blocked.facts, "a blocked read wrote a file")
    answered = Reply(helper.call("dialog", {"action": "dismiss"}, timeout=60))
    ctx.expect(not answered.is_error, f"dismiss failed: {answered.text}")


def read_snapshot_corpus(ctx):
    """ofs-vhe.6: read snapshot on the 5 corpus pages stays within 8,000 characters inline, with the full snapshot in
    the session's spill folder."""
    pages = ensure_corpus_server()
    helper = ctx.helper()
    for page_id, url in pages:
        opened = navigate(ctx, helper, url=url)
        ctx.expect(not opened.is_error, f"{page_id}: navigate failed: {opened.text}")
        reply = read_snapshot(helper)
        ctx.expect(not reply.is_error, f"{page_id}: read failed: {reply.text[:300]}")
        ctx.expect(reply.outcome.startswith("Read the page as a snapshot"), f"{page_id}: outcome {reply.outcome!r}")
        ctx.expect(reply.url == opened.url and reply.title == opened.title, f"{page_id}: url/title differ from navigate")
        full, listed = check_snapshot_file(ctx, page_id, reply, helper.session)
        refs = sum(1 for line in full.splitlines() if not line.startswith("#") and REF.search(line))
        ctx.expect(refs >= len(listed) > 0, f"{page_id}: {len(listed)} inline refs, {refs} in the file")


def tab_ids(record):
    """The tab identifiers of a status record, whatever shape the id encodes as."""
    return [tab["tab"]["rawValue"] if isinstance(tab["tab"], dict) else tab["tab"] for tab in record["tabs"]]


def reattach_same_id(ctx):
    ensure_fixture_server()
    scenarios = ctx.scenarios
    first = ctx.helper()
    target = f"{ORIGIN}/nav-target.html"
    expect_page(ctx, navigate(ctx, first, url=target), target, TARGET_TITLE, True)
    before = scenarios.session_record(scenarios.app_status(), first.session)
    ctx.expect(before and len(before["tabs"]) == 1, f"expected one tab after the first navigation: {before}")
    first.stop()

    second = ctx.helper(session=first.session)
    expect_page(ctx, navigate(ctx, second, action="reload"), target, TARGET_TITLE, False)
    after = scenarios.session_record(scenarios.app_status(), first.session)
    ctx.expect(after is not None, "the session vanished after the reattach")
    ctx.expect(tab_ids(after) == tab_ids(before), f"tab ids changed: {tab_ids(before)} -> {tab_ids(after)}")
    ctx.expect(after["engineSessionID"] == before["engineSessionID"], "the engine session changed across the reattach")
    ctx.expect(after["attachCount"] == 2, f"attachCount is {after['attachCount']}, wanted 2")
    ctx.expect(after["tabs"][0]["url"] == target, f"the ledger lost the page: {after['tabs'][0]}")


def status_icon_states(ctx):
    """ofs-faf.6: the dev hook flips the menubar icon through all five states, and `status --json`
    reads each back as `icon_state`. A dev-signed build is required; the hook refuses anything else."""
    import json
    import subprocess

    helper = str(ctx.scenarios.HELPER)

    def run(*arguments):
        result = subprocess.run([helper, *arguments], capture_output=True, text=True, timeout=60)
        ctx.expect(result.returncode == 0, f"{' '.join(arguments)} exited {result.returncode}: {result.stderr.strip()}")
        return json.loads(result.stdout)

    states = ["no_sessions", "waiting", "acting", "needs_you", "paused_or_error"]
    # ofs-ml8.17: what VoiceOver reads for each state; the app reports the table and the button's own label.
    descriptions = {
        "no_sessions": "Offstage, no sessions",
        "waiting": "Offstage, sessions are waiting",
        "acting": "Offstage, an agent is acting",
        "needs_you": "Offstage, a session needs you",
        "paused_or_error": "Offstage, paused or needs attention",
    }
    try:
        for state in states:
            answer = run("--dev-icon-state", state)
            if "dev hooks are disabled" in answer.get("error", ""):
                ctx.skip("the app is not signed for development, so the icon hook is off")
            ctx.expect(answer.get("icon_state") == state, f"the hook answered {answer} for {state}")
            app = run("status", "--json")["app"]
            reported = app["icon_state"]
            ctx.expect(reported == state, f"status --json reports icon_state {reported}, wanted {state}")
            ctx.expect(app.get("icon_description") == descriptions[state],
                       f"the button's description is {app.get('icon_description')!r} for {state}, wanted {descriptions[state]!r}")
            ctx.expect(app.get("icon_descriptions") == descriptions,
                       f"status --json reports the descriptions {app.get('icon_descriptions')}")
        refused = run("--dev-icon-state", "not-a-state")
        ctx.expect("error" in refused, f"an unknown state was accepted: {refused}")
    finally:
        subprocess.run([helper, "--dev-icon-state", "auto"], capture_output=True, text=True, timeout=60)


def menu_session_badges(ctx):
    """ofs-ml8.1: a session's menu row follows its state within a second, and the app is never activated.
    The rows are read through `status --json` (`app.menu_sessions`, the rows the status item holds), so the menu is
    never opened. Steps: navigate (idle), a 4 s navigate in a thread (driving), its return (idle), the helper's
    end (detached). Each transition records its latency from the event to the first status reply that shows it,
    measured to when that status call started and to when it returned; the returned one must be under 1 s."""
    import json
    import subprocess
    import threading
    import time

    ensure_fixture_server()
    helper_path = str(ctx.scenarios.HELPER)

    def status():
        result = subprocess.run([helper_path, "status", "--json"], capture_output=True, text=True, timeout=30)
        ctx.expect(result.returncode == 0, f"status --json exited {result.returncode}: {result.stderr.strip()}")
        return json.loads(result.stdout)["app"]

    # The menu row shows only the first 6 characters of the session id (SessionMenuRow.shortIDLength), so the id
    # starts with 6 random hex characters: unique to this run, and leftover detached rows of other cases never match.
    import uuid
    helper = ctx.helper(session=f"{uuid.uuid4().hex[:6]}-e2e-{uuid.uuid4().hex[:8]}")
    short_id = helper.session[:6]

    def row_of(app):
        # The row names its Claude session (ofs-l9d); an older app's row has the short id in its title or tooltip.
        for row in app.get("menu_sessions") or []:
            if row.get("claude_session_id") == helper.session:
                return row
        for row in app.get("menu_sessions") or []:
            if "claude_session_id" not in row and f" \u00b7 {short_id} \u00b7 " in f"{row.get('title') or ''}|{row.get('tool_tip') or ''}":
                return row
        return None

    def wait_for(badge, event_time, timeout):
        """Polls every 50 ms for this session's row to show `badge`; returns (started, returned) latencies in seconds."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            asked = time.monotonic()
            app = status()
            answered = time.monotonic()
            row = row_of(app)
            if row is not None and row.get("badge") == badge:
                return asked - event_time, answered - event_time
            time.sleep(0.05)
        ctx.expect(False, f"the row never showed {badge!r} within {timeout} s; last row {row_of(status())}")

    # The line the menu shows beneath the row's title says the state in words (ofs-l9d).
    state_words = {"idle": "Idle", "driving": "Acting", "detached": "Claude session ended"}

    def measure(badge, event_time, timeout):
        started, returned = wait_for(badge, event_time, timeout)
        ctx.record(**{f"{badge}_latency_to_status_start_s": round(started, 3),
                      f"{badge}_latency_to_status_returned_s": round(returned, 3)})
        ctx.expect(returned < 1.0, f"the {badge!r} badge showed {returned:.3f} s after the event (limit 1.0 s)")
        app = status()
        row = row_of(app) or {}
        line = str(row.get("menu_subtitle") or "")
        ctx.expect(row.get("badge") != badge or line.startswith(state_words[badge]),
                   f"the menu's line for {badge!r} reads {line!r}, wanted it to start with {state_words[badge]!r}")
        # An unnamed session's title is its project folder (the helper's scratch folder, named after its session); neither
        # it nor the tooltip shows a profile's id (ofs-4jv).
        title, tip = str(row.get("title") or ""), str(row.get("tool_tip") or "")
        ctx.expect(row.get("claude_session_id") == helper.session and title == helper.project.name and "~" not in title + tip,
                   f"the row's title {title!r} or tooltip {tip!r} is not the folder's, or the row does not name its session")
        drawing = (app.get("status_item") or {}).get("menu_drawing")
        ctx.record(menu_drawing=drawing)
        ctx.expect(drawing in ("cards", "plain"), f"status --json's status_item.menu_drawing is {drawing!r}")

    before = status()["counters"]
    target = f"{ORIGIN}/nav-target.html"
    expect_page(ctx, navigate(ctx, helper, url=target), target, TARGET_TITLE, True)
    measure("idle", time.monotonic(), 5)  # the event is the call's return

    replies = []
    worker = threading.Thread(
        target=lambda: replies.append(navigate(ctx, helper, url=f"{ORIGIN}/api/delay?ms=4000")), daemon=True)
    started_at = time.monotonic()
    worker.start()
    measure("driving", started_at, 3.5)
    worker.join(timeout=30)
    returned_at = time.monotonic()
    ctx.expect(not worker.is_alive() and replies, "the 4 s navigate did not return")
    measure("idle", returned_at, 5)

    stopped_at = time.monotonic()
    helper.stop()
    measure("detached", stopped_at, 5)

    after = status()["counters"]
    for key in ("activations", "frontmost_changes"):
        ctx.record(**{f"{key}_before": before.get(key), f"{key}_after": after.get(key)})
        ctx.expect(after.get(key) == before.get(key), f"{key} changed during the case: {before.get(key)} -> {after.get(key)}")


def status_icon_acting_hold(ctx):
    """ofs-ml8.23: the menu bar icon keeps showing acting for about 1 s after the last call ends, so back-to-back calls
    read as one wave, while `icon_state` follows the calls at once. Read through `status --json` (`app.icon_state` and
    `app.status_item.icon_shown` and `.beam`), so nothing is shown or opened. Steps: a 1.5 s navigate (acting and the
    wave's drawing), its return (assessed waiting, shown acting), a second navigate 0.3 s later (no drop between the two),
    then quiet until the icon shows waiting with no beam. Records the beam's drawing and when the hold ended."""
    import json
    import subprocess
    import threading
    import time

    ensure_fixture_server()
    helper_path = str(ctx.scenarios.HELPER)

    def status():
        result = subprocess.run([helper_path, "status", "--json"], capture_output=True, text=True, timeout=30)
        ctx.expect(result.returncode == 0, f"status --json exited {result.returncode}: {result.stderr.strip()}")
        app = json.loads(result.stdout)["app"]
        item = app.get("status_item") or {}
        return app.get("icon_state"), item.get("icon_shown"), item.get("beam")

    helper = ctx.helper()
    target = f"{ORIGIN}/nav-target.html"
    expect_page(ctx, navigate(ctx, helper, url=target), target, TARGET_TITLE, True)
    time.sleep(1.5)  # past any hold the first navigate left

    def slow_call(replies, ms):
        worker = threading.Thread(
            target=lambda: replies.append(navigate(ctx, helper, url=f"{ORIGIN}/api/delay?ms={ms}")), daemon=True)
        worker.start()
        return worker

    first = []
    worker = slow_call(first, 1500)
    seen = None
    deadline = time.monotonic() + 1.2
    while time.monotonic() < deadline:
        seen = status()
        if seen[0] == "acting":
            break
        time.sleep(0.05)
    ctx.record(while_acting=list(seen or ()))
    ctx.expect(seen is not None and seen[0] == "acting" and seen[1] == "acting", f"while the call ran: {seen}")
    ctx.expect(seen is not None and seen[2] in ("layers", "frames", "still"), f"the beam while acting: {seen}")
    worker.join(timeout=30)
    ctx.expect(not worker.is_alive() and first and not first[0].is_error, "the first slow navigate did not return")
    returned_at = time.monotonic()

    after = status()
    ctx.record(just_after_return=list(after), just_after_return_s=round(time.monotonic() - returned_at, 3))
    ctx.expect(after[1] == "acting", f"the icon dropped out of acting right after the call: {after}")
    ctx.expect(after[0] in ("waiting", "acting"), f"icon_state right after the call: {after}")

    second = []
    time.sleep(max(0.0, 0.3 - (time.monotonic() - returned_at)))
    worker = slow_call(second, 500)
    worker.join(timeout=30)
    ctx.expect(not worker.is_alive() and second and not second[0].is_error, "the second slow navigate did not return")
    ended_at = time.monotonic()

    shown_waiting_after = None
    while time.monotonic() < ended_at + 3:
        state = status()
        if state[1] != "acting":
            shown_waiting_after = time.monotonic() - ended_at
            ctx.expect(state[1] == "waiting" and state[2] == "none", f"after the hold: {state}")
            break
        time.sleep(0.05)
    ctx.record(hold_ended_after_s=None if shown_waiting_after is None else round(shown_waiting_after, 3))
    ctx.expect(shown_waiting_after is not None, "the icon still showed acting 3 s after the last call")
    ctx.expect(shown_waiting_after is None or 0.7 <= shown_waiting_after <= 1.6,
               f"the hold ended {shown_waiting_after} s after the last call (about 1 s wanted)")


def sessions_command(ctx):
    """ofs-ml8.28: `offstage-mcp sessions` and `sessions --json` list the session a helper attached with the id, name,
    profile and state `status --json` gives it, and nothing else; the bundle's Info.plist registers the offstage link
    scheme. Read-only: no link is opened (a link would go to whichever copy of the app Launch Services picks)."""
    import json
    import subprocess

    helper_path = str(ctx.scenarios.HELPER)
    info = json.loads(subprocess.check_output(
        ["/usr/bin/plutil", "-convert", "json", "-o", "-", str(ctx.scenarios.BUNDLE / "Contents/Info.plist")]))
    url_types = info.get("CFBundleURLTypes") or []
    ctx.expect(url_types == [{"CFBundleURLName": info.get("CFBundleIdentifier"), "CFBundleURLSchemes": ["offstage"],
                              "CFBundleTypeRole": "Viewer"}], f"Info.plist registers {url_types}")

    ensure_fixture_server()
    helper = ctx.helper()
    target = f"{ORIGIN}/nav-target.html"
    expect_page(ctx, navigate(ctx, helper, url=target, session_name="E2E sessions"), target, TARGET_TITLE, True)

    def run(*arguments):
        result = subprocess.run([helper_path, *arguments], capture_output=True, text=True, timeout=60)
        ctx.expect(result.returncode == 0, f"{' '.join(arguments)} exited {result.returncode}: {result.stderr.strip()}")
        return result.stdout

    report = json.loads(run("status", "--json"))
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == helper.session), None)
    ctx.expect(record is not None, f"status --json does not list {helper.session}")
    wanted = {"id": helper.session, "name": record.get("session_name"), "profile": record.get("profile"),
              "state": record.get("state")}
    ctx.expect(wanted["name"] == "E2E sessions", f"the session's name is {wanted['name']!r}")
    ctx.expect(wanted["state"] == "attached", f"the session's state is {wanted['state']!r}")

    entries = json.loads(run("sessions", "--json"))
    ctx.expect(isinstance(entries, list), f"sessions --json printed {type(entries).__name__}")
    ctx.expect(all(set(entry) == {"id", "name", "profile", "state"} for entry in entries), f"keys: {entries}")
    ctx.expect(wanted in entries, f"sessions --json lacks {wanted}: {entries}")
    ctx.expect([entry["id"] for entry in entries] == [s["claude_session_id"] for s in report["sessions"]],
               "sessions --json is not in the status report's order")

    lines = run("sessions").splitlines()
    fields = [line.split("\t") for line in lines]
    ctx.expect(all(len(row) == 4 for row in fields), f"a line without four fields: {lines}")
    ctx.expect([helper.session, "E2E sessions", wanted["profile"] or "", "attached"] in fields,
               f"sessions lacks the session: {lines}")
    ctx.expect(target not in "\n".join(lines) and TARGET_TITLE not in "\n".join(lines),
               "sessions printed the page's address or title")
    refused = subprocess.run([helper_path, "sessions", "--all"], capture_output=True, text=True, timeout=60)
    ctx.expect(refused.returncode != 0, "sessions accepted an unknown option")


CASES = {
    "nav-url": nav_url,
    "nav-back": nav_back,
    "nav-forward": nav_forward,
    "nav-reload": nav_reload,
    "read-text-corpus": read_text_corpus,
    "read-snapshot-fixture": read_snapshot_fixture,
    "read-snapshot-corpus": read_snapshot_corpus,
    "reattach-same-id": reattach_same_id,
    "status-icon-states": status_icon_states,
    "menu-session-badges": menu_session_badges,
    "status-icon-acting-hold": status_icon_acting_hold,
    "sessions-command": sessions_command,
}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "nav-url": "session-local",
    "nav-back": "session-local",
    "nav-forward": "session-local",
    "nav-reload": "session-local",
    "read-text-corpus": "session-local",
    "read-snapshot-fixture": "session-local",
    "read-snapshot-corpus": "session-local",
    "reattach-same-id": "session-local",
    "status-icon-states": "app-global: forces the app's menu bar icon through every state",
    "menu-session-badges": ("app-global: compares the app's activation and frontmost counters before and after, and holds "
                            "each menu row change to 1 s"),
    "status-icon-acting-hold": "app-global: reads the app's menu bar icon, which any session's calls change",
    "sessions-command": "app-global: compares the listing of every session of the app across two calls",
}
