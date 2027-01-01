"""Checks the leak gate (harness/e2e/leaks.py, ofs-57v.10) on scratch records and log stand-ins, without the app: run
`python3 -B -I harness/e2e/test_leaks.py`. Starts nothing, runs no log show and contacts nothing."""

import contextlib
import hashlib
import importlib.util
import io
import json
import shutil
import sys
import tempfile
import time
import unittest
from datetime import datetime
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import leaks  # noqa: E402

CREDS = json.loads(leaks.CREDS.read_text())
PASSWORDS = [item["password"] for item in CREDS["items"] if item.get("password")]
TOTP = next(item["totp"] for item in CREDS["items"] if item.get("totp"))
SERVER_SOURCE = leaks.FIXTURE_SERVER.read_text()
COOKIE = leaks.session_cookie(SERVER_SOURCE)
TOKEN = leaks.bearer_token(SERVER_SOURCE)
RFC_SECRET = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"  # RFC 6238's SHA-1 key "12345678901234567890" in base32


def fixture_server():
    spec = importlib.util.spec_from_file_location("fixture_server_for_leaks_test", leaks.FIXTURE_SERVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def log_line(epoch, process, pid, message, category="mcp"):
    stamp = datetime.fromtimestamp(epoch).astimezone().strftime("%Y-%m-%d %H:%M:%S.%f%z")
    return json.dumps({"timestamp": stamp, "processImagePath": f"/private/tmp/stand-in/{process}", "processID": pid,
                       "category": category, "eventMessage": message})


class Values(unittest.TestCase):
    def test_rfc_6238_vectors(self):
        spec = {"secret": RFC_SECRET, "algorithm": "SHA1", "digits": 8, "period": 30}
        for at, code in ((59, "94287082"), (1111111109, "07081804"), (1111111111, "14050471"), (1234567890, "89005924"),
                         (2000000000, "69279037"), (20000000000, "65353130")):
            self.assertEqual(leaks.totp_code(spec, at), code, at)

    def test_codes_match_the_fixture_server(self):
        server = fixture_server()
        now = time.time()
        for step in range(-3, 4):
            at = now + step * 30
            self.assertEqual(leaks.totp_code(TOTP, at), server.totp_code(TOTP, at))

    def test_cookie_is_the_fixture_servers(self):
        self.assertEqual(COOKIE, fixture_server().SESSION)
        self.assertIsNone(leaks.session_cookie("SESSION = 42\n"))

    def test_bearer_token_is_the_fixture_servers(self):
        self.assertEqual(TOKEN, fixture_server().TOKEN)
        self.assertIsNone(leaks.bearer_token("TOKEN = 42\n"))

    def test_spellings(self):
        forms = leaks.spellings('a&b c/d"<e>')
        for form in ('a&b c/d"<e>', "a%26b%20c%2Fd%22%3Ce%3E", "a%26b+c%2Fd%22%3Ce%3E", "a&amp;b c/d&quot;&lt;e&gt;", 'a&b c/d\\"<e>'):
            self.assertIn(form, forms)
        self.assertEqual(forms, sorted(forms, key=len, reverse=True))

    def test_code_is_a_whole_number(self):
        pattern = leaks.code_pattern("123456")
        for text in ("code 123456.", "123456", "(123456)", "'123456' is", "x123456y"):
            self.assertTrue(pattern.search(text), text)
        for text in ("1234567", "0123456", "123456.7", "0.123456", "9.123456", "12345"):
            self.assertFalse(pattern.search(text), text)

    def test_needles(self):
        started = 1_800_000_000.0
        needles, problem = leaks.build_needles(CREDS, SERVER_SOURCE, started, started + 300)
        self.assertEqual(problem, "")
        kinds = [needle.kind for needle in needles]
        self.assertEqual(kinds.count(leaks.PASSWORD), len(PASSWORDS))
        self.assertEqual(kinds.count(leaks.COOKIE), 1)
        self.assertEqual(kinds.count(leaks.BEARER), 1)
        self.assertEqual(kinds.count(leaks.SUMMARY), len(leaks.SPI_SUMMARIES))
        codes = [needle for needle in needles if needle.kind == leaks.CODE]
        # Every period from one before the window (with its margin) to one after it.
        first = int((started - leaks.LOG_MARGIN_BEFORE) // 30) - 1
        last = int((started + 300 + leaks.LOG_MARGIN_AFTER) // 30) + 1
        self.assertEqual(len(codes), last - first + 1)
        self.assertTrue(all(needle.exclusive for needle in needles if needle.kind in (leaks.PASSWORD, leaks.COOKIE)))
        self.assertFalse(any(needle.exclusive for needle in needles if needle.kind in (leaks.CODE, leaks.SUMMARY, leaks.BEARER)))
        code = codes[3]
        low, high = code.window
        self.assertTrue(code.counts_at(low) and code.counts_at(high - 1) and not code.counts_at(high) and not code.counts_at(low - 1))
        self.assertEqual(high - low, 90)

    def test_no_password_or_no_cookie_cannot_be_judged(self):
        self.assertIn("no password", leaks.build_needles({"items": []}, SERVER_SOURCE, 0, 1)[1])
        self.assertIn("SESSION", leaks.build_needles(CREDS, "", 0, 1)[1])
        self.assertIn("TOKEN", leaks.build_needles(CREDS, f'SESSION = "{COOKIE}"\n', 0, 1)[1])


class Masking(unittest.TestCase):
    def setUp(self):
        self.needles, _ = leaks.build_needles(CREDS, SERVER_SOURCE, time.time() - 60, time.time())
        self.matcher = leaks.Matcher(self.needles)

    def test_every_secret_in_an_excerpt_is_masked(self):
        text = f"start {PASSWORDS[0]} and the cookie sid={COOKIE} " + "x" * 200 + f" end {PASSWORDS[1]}"
        found = self.matcher.find(text)
        self.assertEqual({needle.kind for needle, _, _ in found}, {leaks.PASSWORD, leaks.COOKIE})
        for needle, start, end in found:
            excerpt = self.matcher.excerpt(text, start, end)
            self.assertIn("[masked: ", excerpt)
            for value in PASSWORDS + [COOKIE]:
                self.assertNotIn(value, excerpt)

    def test_an_excerpt_never_cuts_a_secret_open(self):
        # A secret that straddles the edge of the context is widened into the excerpt and masked whole.
        filler = "y" * (leaks.EXCERPT - 3)
        text = f"{PASSWORDS[1]}{filler}is not a valid key"
        needle, start, end = next(found for found in self.matcher.find(text) if found[0].kind == leaks.SUMMARY)
        excerpt = self.matcher.excerpt(text, start, end)
        self.assertTrue(excerpt.startswith(f"[masked: {leaks.PASSWORD} login-b]"), excerpt)
        self.assertNotIn(PASSWORDS[1][-3:], excerpt)

    def test_control_characters_are_escaped(self):
        text = "Inserted text into\n\x1b[31m field"
        needle, start, end = self.matcher.find(text)[0]
        self.assertNotIn("\x1b", self.matcher.excerpt(text, start, end))


class Record:
    """A scratch run record and state folder, as harness/e2e/record.py writes them."""

    def __init__(self, provider="fixture", started=None):
        self.root = Path(tempfile.mkdtemp(prefix="offstage-leaks-test-"))
        self.folder = self.root / "record"
        self.state = self.root / "state"
        (self.folder / "helpers/e2e-test-1").mkdir(parents=True)
        (self.state / "spill").mkdir(parents=True)
        now = time.time()
        self.started = started or now - 200
        self.ended = self.started + 150
        self.used = self.started + 60
        self.code = leaks.totp_code(TOTP, self.used)
        self.received = self.folder / "helpers/e2e-test-1/received-abc123.jsonl"
        self.received.write_text(self.response("Filled the username and the password.", 1) + "\n")
        self.run = {"format": leaks.RECORD_FORMAT, "suite": "credentials", "provider": provider, "started": self.started,
                    "ended": self.ended, "sessions": ["e2e-test-1"], "app_pids": [4100],
                    "processes": [{"pid": 4200, "name": "com.apple.WebKit.WebContent"}], "state_folder": str(self.state),
                    "spill_root": str(self.state / "spill"), "downloads_root": str(self.state / "downloads"),
                    "creds_sha256": hashlib.sha256(leaks.CREDS.read_bytes()).hexdigest(),
                    "cases": [{"suite": "credentials", "id": "case-a", "status": "pass", "window": [self.started, self.ended]}]}
        self.log = [log_line(self.used, "Offstage", 4100, "mcp: tools/call answered")]

    @staticmethod
    def response(text, request=7):
        return json.dumps({"jsonrpc": "2.0", "id": request, "result": {"content": [{"type": "text", "text": text}]}})

    def add(self, relative, text, base=None):
        path = (base or self.folder) / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "a") as handle:
            handle.write(text + "\n")
        return path

    def judge(self):
        (self.folder / "run.json").write_text(json.dumps(self.run))
        return leaks.judge(self.folder, leaks.CREDS, self.log, SERVER_SOURCE)

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


class Judging(unittest.TestCase):
    def setUp(self):
        self.record = Record()

    def tearDown(self):
        self.record.close()

    def hits(self):
        return self.record.judge()["hits"]

    def test_clean(self):
        report = self.record.judge()
        self.assertTrue(report["ok"])
        self.assertEqual(report["counts"]["tool response lines"], 1)

    def test_password_in_a_response_names_file_and_line(self):
        self.record.add("helpers/e2e-test-1/received-abc123.jsonl", self.record.response(f"value {PASSWORDS[2]}"))
        hits = self.hits()
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0]["kind"], leaks.PASSWORD)
        self.assertEqual(hits[0]["source"], "tool responses")
        self.assertEqual(hits[0]["where"], "helpers/e2e-test-1/received-abc123.jsonl:2")
        self.assertNotIn(PASSWORDS[2], json.dumps(hits))

    def test_escaped_value_found_once_in_its_decoded_form(self):
        escaped = "".join(f"\\u{ord(ch):04x}" for ch in COOKIE)
        self.record.add("helpers/e2e-test-1/trace-abc123.jsonl", '{"dir":"out","line":"' + escaped + '"}')
        hits = self.hits()
        self.assertEqual([(hit["kind"], hit["where"]) for hit in hits], [(leaks.COOKIE, "helpers/e2e-test-1/trace-abc123.jsonl:1 (decoded)")])

    def test_value_found_raw_is_not_counted_again_decoded(self):
        self.record.add("helpers/e2e-test-1/helper-abc123.jsonl", json.dumps({"event": "x", "detail": PASSWORDS[0]}))
        self.assertEqual(len(self.hits()), 1)

    def test_codes_in_files(self):
        self.record.add("spill/e2e-test-1/read-1-0000.txt", f"the code {self.record.code} went in")
        hits = self.hits()
        self.assertEqual([(hit["kind"], hit["source"]) for hit in hits], [(leaks.CODE, "spill folder (recorded)")])
        self.assertNotIn(self.record.code, json.dumps(hits))

    def test_bearer_token_in_a_spill_file_and_in_the_apps_webkit_log_but_not_another_apps(self):
        self.record.add("spill/e2e-test-1/requests-1-0000.txt", f"seen credentials: {TOKEN}")
        self.record.log.append(log_line(self.record.used, "com.apple.WebKit.Networking", 9999, f"Authorization: Bearer {TOKEN}"))
        hits = self.hits()
        self.assertEqual([(hit["kind"], hit["source"]) for hit in hits], [(leaks.BEARER, "spill folder (recorded)")])
        self.assertNotIn(TOKEN, json.dumps(hits))
        self.record.log.append(log_line(self.record.used, "com.apple.WebKit.Networking", 4200, f"Authorization: Bearer {TOKEN}"))
        self.assertEqual(sorted(hit["source"] for hit in self.hits()), ["spill folder (recorded)", "unified log"])

    def test_code_from_long_before_the_run_is_not_a_code(self):
        old = leaks.totp_code(TOTP, self.record.started - 3600)
        if old not in {leaks.totp_code(TOTP, self.record.started + step * 30) for step in range(-2, 12)}:
            self.record.add("spill/e2e-test-1/read-1-0000.txt", f"an old number {old}")
            self.assertEqual(self.hits(), [])

    def test_code_in_an_offstage_log_line_counts_near_its_period(self):
        self.record.log.append(log_line(self.record.used + 20, "Offstage", 4100, f"typed {self.record.code}", "input"))
        hits = self.hits()
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0]["case"], "credentials/case-a")
        self.assertIn("Offstage[4100] (input)", hits[0]["where"])

    def test_code_in_a_log_line_far_from_its_period_does_not_count(self):
        self.record.log.append(log_line(self.record.used + 600, "Offstage", 4100, f"number {self.record.code}"))
        self.assertEqual(self.hits(), [])

    def test_code_in_the_apps_webkit_process_counts_and_in_another_apps_does_not(self):
        self.record.log.append(log_line(self.record.used, "com.apple.WebKit.WebContent", 9999, f"id {self.record.code}"))
        self.assertEqual(self.hits(), [])
        self.record.log.append(log_line(self.record.used, "com.apple.WebKit.WebContent", 4200, f"id {self.record.code}"))
        self.assertEqual(len(self.hits()), 1)

    def test_password_in_another_apps_webkit_process_counts(self):
        self.record.log.append(log_line(self.record.used, "com.apple.WebKit.Networking", 9999, f"value {PASSWORDS[0]}"))
        hits = self.hits()
        self.assertEqual(len(hits), 1)
        self.assertIn("com.apple.WebKit.Networking[9999]", hits[0]["where"])

    def test_summary_strings(self):
        self.record.log.append(log_line(self.record.used, "com.apple.WebKit.WebContent", 4200,
                                        f"'{self.record.code}' is not a valid key, but we successfully fell back to typing each character"))
        self.record.add("helpers/e2e-test-1/received-abc123.jsonl", self.record.response("Inserted text into input labeled Password"))
        kinds = sorted(hit["label"] for hit in self.hits())
        self.assertEqual(len(kinds), 4)  # the code, two summary strings in the log line, one in the response
        self.assertIn(f'{leaks.SUMMARY} "Inserted text into"', kinds)

    def test_live_spill_and_downloads_named_in_replies(self):
        self.record.add("spill/e2e-test-1/read-3-0000.txt", f"sid={COOKIE}", base=self.record.state)
        self.record.add("downloads/ABCD-1234/report.txt", PASSWORDS[1], base=self.record.state)
        self.record.add("downloads/OTHER-5678/report.txt", PASSWORDS[1], base=self.record.state)
        # As the helper writes a reply line: JSON with every slash escaped.
        line = self.record.response(f"saved {self.record.state}/downloads/ABCD-1234/report.txt").replace("/", "\\/")
        self.record.add("helpers/e2e-test-1/received-abc123.jsonl", line)
        sources = sorted(hit["source"] for hit in self.hits())
        self.assertEqual(sources, ["downloads folder (live)", "spill folder (live)"])

    def test_state_files_only_from_the_allowlist_and_only_when_written_during_the_run(self):
        counters = self.record.add("last-run-counters.json", json.dumps({"x": PASSWORDS[0]}), base=self.record.state)
        self.record.add("settings.json", json.dumps({"x": PASSWORDS[0]}), base=self.record.state)
        self.assertEqual([hit["source"] for hit in self.hits()], ["state folder"])
        old = self.record.started - 3600
        import os
        os.utime(counters, (old, old))
        self.assertEqual(self.hits(), [])

    def test_symbolic_links_are_not_followed(self):
        outside = self.record.add("outside/secret.txt", PASSWORDS[0], base=self.record.root)
        (self.record.folder / "spill/e2e-test-1").mkdir(parents=True)
        (self.record.folder / "spill/e2e-test-1/link.txt").symlink_to(outside)
        self.assertEqual(self.hits(), [])


class CaseAttribution(unittest.TestCase):
    def test_a_moment_names_the_case_whose_window_holds_it(self):
        run = {"cases": [{"suite": "credentials", "id": "a", "window": [100, 110]},
                         {"suite": "credentials", "id": "b", "window": [111, 120]}]}
        self.assertEqual(leaks.case_at(run, 105), "credentials/a")
        self.assertEqual(leaks.case_at(run, 110.5), "")

    def test_overlapping_windows_of_a_parallel_group_name_every_case(self):
        run = {"cases": [{"suite": "credentials", "id": "a", "window": [100, 112]},
                         {"suite": "credentials", "id": "b", "window": [101, 109]},
                         {"suite": "credentials", "id": "a", "window": [130, 140]}]}
        self.assertEqual(leaks.case_at(run, 105), "credentials/a, credentials/b")
        self.assertEqual(leaks.case_at(run, 135), "credentials/a")


class Unjudgeable(unittest.TestCase):
    def setUp(self):
        self.record = Record()

    def tearDown(self):
        self.record.close()

    def refused(self, fragment):
        with self.assertRaises(leaks.Unjudgeable) as raised:
            self.record.judge()
        self.assertIn(fragment, str(raised.exception))

    def test_silent_log(self):
        self.record.log = [log_line(self.record.used, "com.apple.WebKit.WebContent", 9999, "other app")]
        self.refused("proves nothing")

    def test_other_provider(self):
        self.record.run["provider"] = "1password"
        self.refused("--provider fixture")

    def test_changed_creds(self):
        self.record.run["creds_sha256"] = "0" * 64
        self.refused("changed since the run")

    def test_no_responses(self):
        self.record.received.unlink()
        self.refused("no recorded tool responses")

    def test_not_a_record(self):
        self.record.run["format"] = "something else"
        self.refused("is not a run record")

    def test_missing_folder(self):
        with self.assertRaises(leaks.Unjudgeable):
            leaks.judge(self.record.root / "nothing", leaks.CREDS, [], SERVER_SOURCE)


class CommandLine(unittest.TestCase):
    def test_log_show_command_holds_no_value(self):
        record = Record()
        try:
            seen = []

            def fake_run(command, **_):
                seen.append(command)
                return mock.Mock(returncode=0, stdout=log_line(record.used, "Offstage", 4100, "hello") + "\n", stderr="")

            with mock.patch.object(leaks.subprocess, "run", fake_run):
                (record.folder / "run.json").write_text(json.dumps(record.run))
                report = leaks.judge(record.folder, leaks.CREDS, None, SERVER_SOURCE)
            self.assertTrue(report["ok"])
            command = " ".join(seen[0])
            self.assertTrue(seen[0][0] == "/usr/bin/log" and "--predicate" in seen[0])
            for value in PASSWORDS + [COOKIE, record.code] + list(leaks.SPI_SUMMARIES):
                self.assertNotIn(value, command)
        finally:
            record.close()

    def test_log_show_failure_cannot_be_judged(self):
        record = Record()
        try:
            with mock.patch.object(leaks.subprocess, "run", lambda *a, **k: mock.Mock(returncode=1, stdout="", stderr="nope")):
                (record.folder / "run.json").write_text(json.dumps(record.run))
                with self.assertRaises(leaks.Unjudgeable):
                    leaks.judge(record.folder, leaks.CREDS, None, SERVER_SOURCE)
        finally:
            record.close()

    def test_exit_codes_and_masked_output(self):
        record = Record()
        try:
            (record.folder / "run.json").write_text(json.dumps(record.run))
            log = record.root / "log.ndjson"
            log.write_text("\n".join(record.log) + "\n")
            for planted, wanted in ((None, 0), (PASSWORDS[0], 1)):
                if planted:
                    record.add("helpers/e2e-test-1/received-abc123.jsonl", record.response(planted))
                output = io.StringIO()
                with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                    code = leaks.main([str(record.folder), "--log-file", str(log)])
                self.assertEqual(code, wanted, output.getvalue())
                for value in PASSWORDS + [COOKIE]:
                    self.assertNotIn(value, output.getvalue())
            output = io.StringIO()
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                self.assertEqual(leaks.main([str(record.root / "missing"), "--log-file", str(log)]), 2)
                self.assertEqual(leaks.main([]), 2)
        finally:
            record.close()

    def test_log_time(self):
        self.assertAlmostEqual(leaks.parse_log_time("2026-12-31 10:22:33.500000-0800"),
                               datetime.fromisoformat("2026-12-31T10:22:33.500000-08:00").timestamp())
        self.assertIsNone(leaks.parse_log_time("yesterday"))


if __name__ == "__main__":
    unittest.main(verbosity=1)
