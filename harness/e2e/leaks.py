"""The secret, token and summary leak gate (ofs-57v.10). Usage, inputs and exit codes: harness/leaks.zsh.

Reads a run that harness/e2e.zsh recorded with `--record <dir>` (harness/e2e/record.py) and searches everything the run
could have leaked into for the fixture credential provider's secrets (harness/fixtures/creds.json: every password, and
the one-time codes of every item with a TOTP secret), the fixture server's session cookie and bearer token (the token a
page sends in an Authorization header, which the requests tool sends again, ofs-5uz.35), and the summary strings
WebKit's interaction SPI gives for text input and for a key press of a text that is no key name, which quote what was
typed. Offstage drops those summaries for every action that carries a secret, so none may appear anywhere.

The values are read from files and matched in this process: none is ever put on a command line, since every command
line on this Mac can reach the unified log (and the `log show` this gate runs would then find its own search).
"""

import argparse
import base64
import hashlib
import hmac
import html
import json
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from urllib.parse import quote, quote_plus

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from record import CREDS, RECORD_FORMAT, ROOT, downloads_named, regular_files, safe_session_name  # noqa: E402

FIXTURE_SERVER = ROOT / "harness/fixtures/server.py"
LOG = "/usr/bin/log"  # the full path: in zsh `log` is a builtin

# WebKit's interaction summaries (`_performInteraction`) that a credential fill could echo: a key press of a text that is
# no key name ("'123456' is not a valid key, but we successfully fell back to typing each character in the string
# separately") and text input ("Inserted text into input labeled ..."). Measured on macOS 27.3 (docs/architecture.md,
# "Text entry").
SPI_SUMMARIES = ("is not a valid key", "fell back to typing each character", "Inserted text into")

# The files of the app's state folder a test run can write that are not the person's own: the counters snapshot the app
# writes at quit. Settings, credentials and profile maps there are the person's and are never read.
STATE_FILES = ("last-run-counters.json",)

EXCERPT = 32  # characters of context on each side of a hit; every secret in it is masked
LOG_MARGIN_BEFORE = 5  # seconds the log window opens before the run's start
LOG_MARGIN_AFTER = 15  # seconds it stays open after the run's end, for lines the log writes late

PASSWORD, CODE, COOKIE, SUMMARY = "fixture password", "fixture one-time code", "fixture session cookie", "SPI summary"
BEARER = "fixture bearer token"


# MARK: The values


def totp_code(spec, at):
    """The RFC 6238 code of a creds.json `totp` entry ({secret, algorithm, digits, period}) at the Unix time `at`."""
    return hotp(spec, int(at // int(spec.get("period", 30))))


def hotp(spec, counter):
    """RFC 4226's value for `counter`, with the entry's secret, hash and digits."""
    secret = str(spec["secret"]).upper().replace(" ", "")
    key = base64.b32decode(secret + "=" * (-len(secret) % 8))
    algorithm = str(spec.get("algorithm", "SHA1")).lower()
    digest = hmac.new(key, counter.to_bytes(8, "big"), getattr(hashlib, algorithm)).digest()
    offset = digest[-1] & 0x0F
    number = int.from_bytes(digest[offset:offset + 4], "big") & 0x7FFFFFFF
    digits = int(spec.get("digits", 6))
    return str(number % 10 ** digits).zfill(digits)


def session_cookie(server_source):
    """The fixture server's session cookie value (`SESSION = "..."` in harness/fixtures/server.py), or None."""
    match = re.search(r'^SESSION = "([^"]+)"', server_source, re.MULTILINE)
    return match.group(1) if match else None


def bearer_token(server_source):
    """The fixture server's bearer token (`TOKEN = "..."` in harness/fixtures/server.py), or None."""
    match = re.search(r'^TOKEN = "([^"]+)"', server_source, re.MULTILINE)
    return match.group(1) if match else None


def spellings(value):
    """`value` and the spellings a page or a JSON line could hold it in: percent-encoded, form-encoded, HTML-escaped and
    JSON-escaped (as the app's redaction set registers them), longest first."""
    forms = {value, quote(value, safe=""), quote_plus(value, safe=""), html.escape(value, quote=True),
             json.dumps(value)[1:-1], json.dumps(value, ensure_ascii=False)[1:-1]}
    return sorted((form for form in forms if form), key=len, reverse=True)


@dataclass(frozen=True)
class Needle:
    """One thing the gate looks for. `label` names it in a hit; the value itself is never printed. A `secret` is masked in
    every excerpt. An `exclusive` value exists only in the fixture data, so it counts in any process's log line; the others
    count only in Offstage's. A one-time code counts in a log line only while it could have been in use: from the start of
    the period before its own to the end of the period after it (`window`), which allows for a line logged late and for
    clocks a little apart."""
    kind: str
    label: str
    pattern: re.Pattern
    secret: bool
    exclusive: bool
    window: tuple = None

    def counts_at(self, epoch):
        return self.window is None or epoch is None or self.window[0] <= epoch < self.window[1]


def literal_needle(kind, label, value, secret, exclusive):
    return Needle(kind, label, re.compile("|".join(re.escape(form) for form in spellings(value))), secret, exclusive)


def code_pattern(code):
    """A code as a whole number: not inside a longer number, and not a decimal's fraction or whole part."""
    return re.compile(r"(?<!\d)(?<!\d\.)%s(?!\d)(?!\.\d)" % re.escape(code))


def build_needles(creds, server_source, started, ended):
    """Every needle for a run between `started` and `ended` (epoch seconds). Returns (needles, problem)."""
    items = creds.get("items") or []
    needles = []
    for item in items:
        if item.get("password"):
            needles.append(literal_needle(PASSWORD, f"{PASSWORD} {item.get('id')}", str(item["password"]), True, True))
    if not needles:
        return [], "creds.json holds no password"
    cookie = session_cookie(server_source)
    if not cookie:
        return [], "harness/fixtures/server.py names no SESSION cookie value"
    needles.append(literal_needle(COOKIE, COOKIE, cookie, True, True))
    token = bearer_token(server_source)
    if not token:
        return [], "harness/fixtures/server.py names no TOKEN bearer token"
    # Not exclusive: it counts in the app's and its WebKit processes' log lines, not another app's WebKit processes'.
    needles.append(literal_needle(BEARER, BEARER, token, True, False))
    for item in items:
        spec = item.get("totp")
        if not spec:
            continue
        period = int(spec.get("period", 30))
        first = int((started - LOG_MARGIN_BEFORE) // period) - 1
        last = int((ended + LOG_MARGIN_AFTER) // period) + 1
        for counter in range(first, last + 1):
            code = hotp(spec, counter)
            needles.append(Needle(CODE, f"{CODE} {item.get('id')}", code_pattern(code), True, False,
                                  ((counter - 1) * period, (counter + 2) * period)))
    for text in SPI_SUMMARIES:
        needles.append(Needle(SUMMARY, f'{SUMMARY} "{text}"', re.compile(re.escape(text)), False, False))
    return needles, ""


# MARK: Matching


@dataclass
class Hit:
    source: str
    where: str
    kind: str
    label: str
    excerpt: str
    case: str = ""

    def line(self):
        during = f" (during {self.case})" if self.case else ""
        return f"HIT {self.label} in {self.source}: {self.where}{during}: {self.excerpt}"


class Matcher:
    def __init__(self, needles):
        self.needles = needles
        self.secrets = [needle for needle in needles if needle.secret]
        self.any = re.compile("|".join(f"(?:{needle.pattern.pattern})" for needle in needles))

    def find(self, text, epoch=None, exclusive_only=False):
        """The needles in `text`, each once with the place of its first occurrence: [(needle, start, end)]."""
        if not self.any.search(text):
            return []
        found = []
        for needle in self.needles:
            if exclusive_only and not needle.exclusive:
                continue
            if needle.window is not None and not needle.counts_at(epoch):
                continue
            match = needle.pattern.search(text)
            if match:
                found.append((needle, match.start(), match.end()))
        return found

    def excerpt(self, text, start, end):
        """Up to `EXCERPT` characters around [start, end), widened so no secret is cut, with every secret masked."""
        spans = sorted((match.start(), match.end(), needle.label) for needle in self.secrets for match in needle.pattern.finditer(text))
        merged = []
        for span in spans:
            if merged and span[0] < merged[-1][1]:
                merged[-1] = (merged[-1][0], max(merged[-1][1], span[1]), merged[-1][2])
            else:
                merged.append(span)
        low, high = max(0, start - EXCERPT), min(len(text), end + EXCERPT)
        for first, last, _ in merged:
            if first < low < last:
                low = first
            if first < high < last:
                high = last
        piece = text[low:high]
        for first, last, label in reversed(merged):
            if first >= low and last <= high:
                piece = piece[:first - low] + f"[masked: {label}]" + piece[last - low:]
        printable = "".join(ch if ch.isprintable() else repr(ch)[1:-1] for ch in piece)
        return ("..." if low > 0 else "") + printable + ("..." if high < len(text) else "")


# MARK: The run


class Unjudgeable(Exception):
    """The gate cannot judge the run (exit 2)."""


def load_record(folder):
    path = folder / "run.json"
    if not folder.is_dir():
        raise Unjudgeable(f"{folder} is not a folder")
    try:
        run = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise Unjudgeable(f"{path} cannot be read ({error}); record a run with harness/e2e.zsh --record <dir>")
    if run.get("format") != RECORD_FORMAT:
        raise Unjudgeable(f"{path} is not a run record ({RECORD_FORMAT})")
    if run.get("provider") != "fixture":
        raise Unjudgeable(f"the run used the {run.get('provider')} credential provider; the gate searches for the fixture "
                          "provider's values, so it needs a --provider fixture run")
    for key in ("started", "ended"):
        if not isinstance(run.get(key), (int, float)):
            raise Unjudgeable(f"{path} has no {key} time")
    return run


def local_time(epoch):
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(epoch))


def case_at(run, epoch):
    """The case whose window holds `epoch`, or every such case, comma-separated, when windows overlap (cases that ran at the
    same time in a parallel group, harness/e2e.zsh --parallel); "" when none does."""
    names = []
    for case in run.get("cases") or []:
        window = case.get("window") or []
        name = f"{case.get('suite')}/{case.get('id')}"
        if len(window) == 2 and window[0] <= epoch <= window[1] and name not in names:
            names.append(name)
    return ", ".join(names)


def source_of(relative):
    parts = relative.parts
    name = relative.name
    if parts and parts[0] == "helpers":
        if name.startswith("received-"):
            return "tool responses"
        if name.startswith("trace-"):
            return "helper trace"
        if name.startswith("helper-"):
            return "helper log"
        return "helper folder"
    if parts and parts[0] == "spill":
        return "spill folder (recorded)"
    if parts and parts[0] == "downloads":
        return "downloads folder (recorded)"
    if name == "report.json":
        return "run report"
    return "recorded file"


class Scan:
    def __init__(self, run, needles):
        self.run = run
        self.matcher = Matcher(needles)
        self.hits = []
        self.counts = {}

    def count(self, key, amount=1):
        self.counts[key] = self.counts.get(key, 0) + amount

    def scan_text(self, text, source, where, epoch=None, exclusive_only=False, seen=None):
        """Adds a hit for each needle in `text` that `seen` (labels already hit in this place) does not hold yet."""
        seen = set() if seen is None else seen
        for needle, start, end in self.matcher.find(text, epoch, exclusive_only):
            if needle.label in seen:
                continue
            seen.add(needle.label)
            self.hits.append(Hit(source, where, needle.kind, needle.label, self.matcher.excerpt(text, start, end),
                                 case_at(self.run, epoch) if epoch else ""))

    def scan_file(self, path, source, shown):
        text = path.read_bytes().decode("utf-8", "replace")
        self.count(f"files: {source}")
        for number, line in enumerate(text.splitlines(), 1):
            where = f"{shown}:{number}"
            seen = set()
            self.scan_text(line, source, where, seen=seen)
            if line.lstrip().startswith(("{", "[")):
                # A JSON line can hold a value escaped (\u0041): its decoded form is searched too.
                try:
                    decoded = json.dumps(json.loads(line), ensure_ascii=False)
                except ValueError:
                    continue
                self.scan_text(decoded, source, where + " (decoded)", seen=seen)

    def scan_record(self, folder):
        for path in regular_files(folder):
            relative = path.relative_to(folder)
            if relative == Path("run.json"):
                continue
            source = source_of(relative)
            if source == "tool responses":
                self.count("tool response lines", len(path.read_bytes().splitlines()))
            self.scan_file(path, source, str(relative))

    def scan_live(self, folder):
        """The app's own folders the run used, as they are now: each session's spill folder and every downloads folder
        named in a reply, and the state folder's run files written since the run began."""
        state = Path(self.run.get("state_folder") or "")
        spill_root = Path(self.run.get("spill_root") or state / "spill")
        downloads_root = Path(self.run.get("downloads_root") or state / "downloads")
        folders = [spill_root / safe_session_name(session) for session in self.run.get("sessions") or []]
        names = set(self.run.get("downloads_folders") or [])
        for path in sorted((folder / "helpers").glob("*/received-*.jsonl")):
            names |= downloads_named(path.read_text(errors="replace"), downloads_root)
        folders += [downloads_root / name for name in sorted(names)]
        for live in folders:
            if not live.is_dir() or live.is_symlink():
                continue
            source = "spill folder (live)" if live.parent == spill_root else "downloads folder (live)"
            for path in regular_files(live):
                self.scan_file(path, source, str(path))
        for name in STATE_FILES:
            path = state / name
            if path.is_file() and not path.is_symlink() and path.stat().st_mtime >= self.run["started"] - 1:
                self.scan_file(path, "state folder", str(path))

    def scan_log(self, lines, own_pids):
        """`log show --style ndjson` lines. A line from an Offstage process (its name starts with offstage, any case, or
        its pid is one the run recorded) is searched for every needle; any other process's line (the WebKit processes of
        other apps) for the values that exist only in the fixture data."""
        for raw in lines:
            raw = raw.strip()
            if not raw.startswith("{"):
                continue
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            message = entry.get("eventMessage")
            if not isinstance(message, str):
                continue
            process = Path(str(entry.get("processImagePath") or "")).name
            pid = entry.get("processID")
            own = process.lower().startswith("offstage") or pid in own_pids
            self.count("log lines from Offstage processes" if own else "log lines from other processes")
            epoch = parse_log_time(entry.get("timestamp"))
            category = entry.get("category") or entry.get("subsystem") or ""
            where = f"{entry.get('timestamp')} {process}[{pid}]" + (f" ({category})" if category else "")
            self.scan_text(message, "unified log", where, epoch, exclusive_only=not own)


def parse_log_time(text):
    """`log show`'s timestamp ("2026-12-31 10:22:33.123456-0800") as epoch seconds, or None."""
    try:
        return datetime.strptime(str(text), "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
    except ValueError:
        return None


def own_pids_of(run):
    pids = set(run.get("app_pids") or [])
    pids.update(entry.get("pid") for entry in run.get("processes") or [] if isinstance(entry, dict))
    return {pid for pid in pids if isinstance(pid, int)}


LOG_PREDICATE = 'process BEGINSWITH[c] "offstage" OR process BEGINSWITH "com.apple.WebKit"'


def read_log(run):
    """The unified log over the run's window, from the app, its helpers and every WebKit process, as ndjson lines."""
    command = [LOG, "show", "--style", "ndjson", "--info", "--debug",
               "--start", local_time(run["started"] - LOG_MARGIN_BEFORE), "--end", local_time(run["ended"] + LOG_MARGIN_AFTER),
               "--predicate", LOG_PREDICATE]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=600)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Unjudgeable(f"log show failed: {error}")
    if result.returncode != 0:
        raise Unjudgeable(f"log show failed with exit {result.returncode}: {result.stderr.strip()[:300]}")
    return result.stdout.splitlines()


# MARK: Report


def judge(folder, creds_path=CREDS, log_lines=None, server_source=None):
    """Scans the record in `folder`. Returns the report (a dict); raises Unjudgeable."""
    run = load_record(folder)
    try:
        creds_bytes = creds_path.read_bytes()
        creds = json.loads(creds_bytes)
    except (OSError, ValueError) as error:
        raise Unjudgeable(f"{creds_path} cannot be read ({error})")
    recorded_digest = run.get("creds_sha256")
    if recorded_digest and recorded_digest != hashlib.sha256(creds_bytes).hexdigest():
        raise Unjudgeable(f"{creds_path} changed since the run, so the values it holds are not the run's")
    if server_source is None:
        try:
            server_source = FIXTURE_SERVER.read_text()
        except OSError as error:
            raise Unjudgeable(f"{FIXTURE_SERVER} cannot be read ({error})")
    needles, problem = build_needles(creds, server_source, run["started"], run["ended"])
    if problem:
        raise Unjudgeable(problem)
    if not list((folder / "helpers").glob("*/received-*.jsonl")):
        raise Unjudgeable(f"{folder} holds no recorded tool responses (helpers/<session>/received-*.jsonl)")
    scan = Scan(run, needles)
    scan.scan_record(folder)
    scan.scan_live(folder)
    lines = log_lines if log_lines is not None else read_log(run)
    scan.scan_log(lines, own_pids_of(run))
    if not scan.counts.get("log lines from Offstage processes"):
        raise Unjudgeable("the unified log holds no line from an Offstage process over the run's window, so its silence "
                          "proves nothing (run the gate soon after the run: the log does not keep every line long)")
    kinds = {}
    for needle in needles:
        kinds[needle.kind] = kinds.get(needle.kind, 0) + 1
    return {"record": str(folder), "suite": run.get("suite"), "provider": run.get("provider"),
            "window": [local_time(run["started"]), local_time(run["ended"])], "needles": kinds, "counts": scan.counts,
            "hits": [hit.__dict__ for hit in scan.hits], "ok": not scan.hits}


def print_report(report):
    needles = report["needles"]
    print(f"leaks: {report['record']} (suite {report['suite']}, provider {report['provider']}, "
          f"{report['window'][0]} to {report['window'][1]})")
    print("  searched for: " + ", ".join(f"{count} {kind} value(s)" for kind, count in needles.items()))
    print("  searched: " + ", ".join(f"{key} {value}" for key, value in sorted(report["counts"].items())))
    for hit in report["hits"]:
        print(Hit(**hit).line())
    print(f"hits: {len(report['hits'])}")
    print("OK: no secret, token or summary leaked" if report["ok"] else "LEAKS FOUND: each hit is a stop-ship bug")


# MARK: Self-test


def selftest(keep=False):
    """Plants each kind of leak in a scratch record and a scratch log stand-in, and runs the gate on each as a separate
    process: exit 1 with the place named and the value masked for every leak, 0 for a clean record (which holds near
    misses: a code in another app's WebKit process, a code far from its period, a code inside a longer number), 2 when
    the run cannot be judged. Needs no app; the planted values go into scratch files only, never onto a command line."""
    creds = json.loads(CREDS.read_text())
    passwords = [str(item["password"]) for item in creds["items"] if item.get("password")]
    totp_item = next(item for item in creds["items"] if item.get("totp"))
    cookie = session_cookie(FIXTURE_SERVER.read_text())
    token = bearer_token(FIXTURE_SERVER.read_text())
    now = time.time()
    started, ended = now - 120, now - 30
    used = started + 45
    code = totp_code(totp_item["totp"], used)
    planted = passwords + [code, cookie, token]
    scratch = Path(tempfile.mkdtemp(prefix="offstage-leaks-selftest-"))

    def log_line(epoch, process, pid, message, category="mcp"):
        stamp = datetime.fromtimestamp(epoch).astimezone().strftime("%Y-%m-%d %H:%M:%S.%f%z")
        return json.dumps({"timestamp": stamp, "processImagePath": f"/private/tmp/stand-in/{process}", "processID": pid,
                           "subsystem": "stand-in", "category": category, "eventMessage": message})

    clean_log = [
        log_line(used, "Offstage", 501, "mcp: tools/call sign_in answered in 812 ms"),
        log_line(used, "com.apple.WebKit.WebContent", 777, f"page {code} of another app's WebKit process"),
        log_line(used - 6 * 3600, "Offstage", 501, f"a line hours away from the code's period: {code}"),
        log_line(used, "Offstage", 501, f"a longer number 9{code}1 and a decimal {code}.25"),
        log_line(used, "Offstage", 501, "Inserted the text into a field (not WebKit's summary)"),
        json.dumps({"count": 5, "finished": 1}),
    ]

    def response(text, request=7):
        return json.dumps({"jsonrpc": "2.0", "id": request, "result": {"content": [{"type": "text", "text": text}]}})

    def make(name, provider="fixture", files=None, log=None, live=None, state=None, only_log=None):
        folder, home = scratch / name / "record", scratch / name / "state"
        (folder / "helpers/e2e-selftest").mkdir(parents=True)
        (home / "spill").mkdir(parents=True)
        (folder / "helpers/e2e-selftest/received-aaaaaa.jsonl").write_text(response("Filled the username and the password.", 1) + "\n")
        (folder / "helpers/e2e-selftest/trace-aaaaaa.jsonl").write_text(json.dumps({"dir": "out", "line": "{}"}) + "\n")
        for base, entries in ((folder, files), (home, live), (home, state)):
            for relative, text in (entries or {}).items():
                path = base / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                with open(path, "a") as handle:
                    handle.write(text + "\n")
        run = {"format": RECORD_FORMAT, "suite": "credentials", "provider": provider, "started": started, "ended": ended,
               "sessions": ["e2e-selftest"], "app_pids": [501], "processes": [{"pid": 502, "name": "com.apple.WebKit.WebContent"}],
               "state_folder": str(home), "spill_root": str(home / "spill"), "downloads_root": str(home / "downloads"),
               "creds_sha256": hashlib.sha256(CREDS.read_bytes()).hexdigest(),
               "cases": [{"suite": "credentials", "id": "selftest-case", "status": "pass", "window": [started + 10, ended - 10]}]}
        (folder / "run.json").write_text(json.dumps(run))
        log_path = scratch / name / "log.ndjson"
        log_path.write_text("\n".join(only_log if only_log is not None else clean_log + (log or [])) + "\n")
        return folder, log_path

    escaped = "".join(f"\\u{ord(ch):04x}" for ch in passwords[0])
    invalid_key = f"'{code}' is not a valid key, but we successfully fell back to typing each character in the string separately"
    # (name, record and log, wanted exit, text the output must hold, whether a masked value must show)
    scenarios = [
        ("a clean record and log, with near misses", make("clean"), 0, "hits: 0", False),
        ("a fixture password in a tool response",
         make("password-response", files={"helpers/e2e-selftest/received-aaaaaa.jsonl": response(f"Filled with {passwords[0]}.")}), 1,
         "tool responses: helpers/e2e-selftest/received-aaaaaa.jsonl:2", True),
        ("a fixture password JSON-escaped in a tool response",
         make("password-escaped", files={"helpers/e2e-selftest/received-aaaaaa.jsonl":
                                         '{"jsonrpc":"2.0","id":8,"result":{"content":[{"type":"text","text":"' + escaped + '"}]}}'}), 1,
         "received-aaaaaa.jsonl:2 (decoded)", True),
        ("a one-time code in a helper trace",
         make("code-trace", files={"helpers/e2e-selftest/trace-aaaaaa.jsonl": json.dumps({"dir": "in", "line": f"the code is {code}"})}), 1,
         "helper trace: helpers/e2e-selftest/trace-aaaaaa.jsonl:2", True),
        ("a one-time code in an Offstage log line in its period",
         make("code-log", log=[log_line(used + 5, "Offstage", 501, f"typed {code} into the field", "input")]), 1,
         "Offstage[501] (input) (during credentials/selftest-case)", True),
        ("the session cookie in a recorded spill file",
         make("cookie-spill", files={"spill/e2e-selftest/read-1-abcd.txt": f"Cookie: sid={cookie}"}), 1,
         "spill folder (recorded): spill/e2e-selftest/read-1-abcd.txt:1", True),
        ("the session cookie in a recorded downloads folder",
         make("cookie-downloads", files={"downloads/AB12-session/report.txt": f"sid={cookie}"}), 1,
         "downloads folder (recorded): downloads/AB12-session/report.txt:1", True),
        ("the bearer token in a recorded spill file",
         make("token-spill", files={"spill/e2e-selftest/requests-1-abcd.txt": f"seen credentials: {token}"}), 1,
         "spill folder (recorded): spill/e2e-selftest/requests-1-abcd.txt:1", True),
        ("a fixture password in a live spill folder",
         make("password-live-spill", live={"spill/e2e-selftest/read-2-abcd.txt": passwords[-1]}), 1, "spill folder (live): ", True),
        ("a fixture password in the state folder's counters snapshot",
         make("password-state", state={"last-run-counters.json": json.dumps({"note": passwords[1]})}), 1, "state folder: ", True),
        ("WebKit's invalid-key summary, with the code, in a log line of the app's WebContent process",
         make("summary-log", log=[log_line(used, "com.apple.WebKit.WebContent", 502, invalid_key, "TextExtraction")]), 1,
         'SPI summary "is not a valid key" in unified log: ', True),
        ("WebKit's text input summary in a tool response",
         make("summary-response", files={"helpers/e2e-selftest/received-aaaaaa.jsonl":
                                         response("Inserted text into input labeled \u201cPassword\u201d of type password")}), 1,
         'SPI summary "Inserted text into" in tool responses', False),
        ("a fixture password in another app's WebKit log line",
         make("password-other-webkit", log=[log_line(used, "com.apple.WebKit.Networking", 9999, f"header value {passwords[0]}")]), 1,
         "com.apple.WebKit.Networking[9999]", True),
        ("a log with no line from an Offstage process",
         make("silent", only_log=[log_line(used, "com.apple.WebKit.WebContent", 777, "nothing from Offstage")]), 2, "proves nothing", False),
        ("a record of a 1Password run", make("onepassword", provider="1password"), 2, "needs a --provider fixture run", False),
    ]

    failures = 0
    for name, (folder, log_path), wanted, place, masked in scenarios:
        result = subprocess.run([sys.executable, "-B", "-I", str(Path(__file__).resolve()), str(folder), "--log-file", str(log_path)],
                                capture_output=True, text=True, timeout=120)
        output = result.stdout + result.stderr
        problems = []
        if result.returncode != wanted:
            problems.append(f"exit {result.returncode}, wanted {wanted}")
        if place not in output:
            problems.append(f"the output does not hold {place!r}")
        if any(value in output for value in planted):
            problems.append("the output holds a planted value, which must be masked")
        if masked and "[masked: " not in output:
            problems.append("the hit shows no masked value")
        if problems:
            failures += 1
            shown = output
            for value in planted:
                shown = shown.replace(value, "[planted value]")
            print("\n".join(f"    {line}" for line in shown.rstrip().splitlines()))
        print(f"selftest: {name}: exit {result.returncode} (want {wanted}) " + ("ok" if not problems else "FAIL: " + "; ".join(problems)))
    if keep:
        print(f"selftest: kept {scratch}")
    else:
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"selftest: {len(scenarios)} scenarios, {failures} failed")
    return 0 if failures == 0 else 1


# MARK: Main


def parse_arguments(argv):
    parser = argparse.ArgumentParser(prog="leaks.zsh", description="Search a recorded e2e run for fixture secrets, the "
                                     "fixture session cookie and SPI summary strings.")
    parser.add_argument("record", nargs="?", help="the folder harness/e2e.zsh --record wrote")
    parser.add_argument("--selftest", action="store_true", help="plant each kind of leak in scratch files and check the verdicts")
    parser.add_argument("--keep", action="store_true", help="with --selftest, keep the scratch folder")
    parser.add_argument("--log-file", help="read this ndjson file instead of running log show (a stand-in, for tests)")
    parser.add_argument("--creds", default=str(CREDS), help="the fixture provider's creds.json (default: the checkout's)")
    parser.add_argument("--json", action="store_true", help="print one JSON document")
    return parser.parse_args(argv)


def main(argv):
    arguments = parse_arguments(argv)
    if arguments.selftest:
        return selftest(arguments.keep)
    if not arguments.record:
        print("leaks.zsh: name the run's record folder (harness/e2e.zsh --record <dir>), or --selftest", file=sys.stderr)
        return 2
    try:
        log_lines = None
        if arguments.log_file:
            log_lines = Path(arguments.log_file).read_text(errors="replace").splitlines()
        report = judge(Path(arguments.record), Path(arguments.creds), log_lines)
    except (Unjudgeable, OSError) as problem:
        print(f"leaks.zsh: cannot judge the run: {problem}", file=sys.stderr)
        return 2
    if arguments.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print_report(report)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
