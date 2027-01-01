#!/bin/zsh
# The secret, token and summary leak gate (ofs-57v.10): searches a recorded credentials suite run for every value that must
# never leave Offstage's secret paths. Unattended: no app, no 1Password, nothing to approve.
#
#   harness/e2e.zsh --suite credentials --provider fixture --record build/harness/leaks/<stamp>
#   harness/leaks.zsh build/harness/leaks/<stamp> [--json] [--log-file <ndjson>] [--creds <creds.json>]
#   harness/leaks.zsh --selftest [--keep]
#
# What it looks for (harness/e2e/leaks.py), each value read from a file and matched in-process, never put on a command
# line (every command line on this Mac can reach the unified log, which this gate then searches):
#   - every password in harness/fixtures/creds.json, as written and percent-, form-, HTML- and JSON-escaped;
#   - the one-time codes of every creds.json item with a TOTP secret, computed here (RFC 6238) for every period from one
#     before the run's start to one after its end, as whole numbers (not inside a longer number or a decimal). In a log
#     line a code counts only from the period before its own to the one after it, by the line's own time;
#   - the fixture server's session cookie value (harness/fixtures/server.py, SESSION);
#   - the fixture server's bearer token (TOKEN), which pages send in an Authorization header that the requests tool sends
#     again (ofs-5uz.35), in the record and in the app's and its WebKit processes' log lines;
#   - the summaries WebKit's interaction SPI gives that quote what was typed: "is not a valid key", "fell back to typing
#     each character" (a key press of a text that is no key name) and "Inserted text into" (text input).
#
# Where it looks:
#   - the record's files (harness/e2e/record.py): every line each helper sent (the tool responses, unredacted), each
#     helper's trace and event log, the spill and downloads copies, and the runner's report. A JSON line is searched as
#     written and decoded, so an escaped value (\u0041) counts too;
#   - the app's folders the run used, as they are now: each recorded session's spill folder, each downloads folder a
#     reply named, and in the state folder only the files a test run writes (last-run-counters.json, when written since
#     the run began). The person's own files there (settings, credentials, profiles) are never read;
#   - /usr/bin/log show --info --debug over the run's window (5 s before its start to 15 s after its end) for the app,
#     offstage-mcp and every com.apple.WebKit process. A line from an Offstage process (by name, or a pid the run recorded:
#     the app's and the WebKit processes its status listed) is searched for everything; a line from another app's WebKit
#     process only for the values that exist nowhere but in the fixture data (the passwords and the cookie).
#
# Output: one line per hit, naming the value's kind and item (never the value), the place (file and line, or the log
# line's time, process, pid and category, and the case whose window holds it), and up to 32 characters each side with
# every secret in them masked; then hits: N. --json prints one document instead.
#
# Exit 0: no hit. Exit 1: at least one hit (each is a stop-ship bug). Exit 2: the run cannot be judged: no record folder
# or run.json, a run not on the fixture provider, creds.json changed since the run, no recorded tool response, log show
# failing, or no log line at all from an Offstage process over the window (its silence would prove nothing; run the gate
# soon after the run, since the log does not keep every line long).
#
# --log-file reads that ndjson file (log show --style ndjson) in place of running log show, for tests. --selftest plants
# each kind of leak in scratch record folders and scratch log stand-ins (a password in a response, escaped in a response,
# in a live spill folder, in the counters snapshot and in another app's WebKit log line; a code in a trace and in an
# Offstage log line; the cookie in recorded spill and downloads copies; each summary) and checks exit 1 with the place
# named and the value masked for each, exit 0 for a clean record holding near misses (a code far from its period, inside a
# longer number, in another app's WebKit line), and exit 2 for a silent log and a 1Password run. It needs no app.
# The helpers' Python unit tests: harness/e2e/test_leaks.py and test_record.py.
set -uo pipefail

root=${0:A:h:h}
exec python3 -B -I $root/harness/e2e/leaks.py "$@"
