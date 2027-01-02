"""The handoff suite: an agent hands a page to the person with `request_human` and waits (ofs-ml8.6).

No case opens a window: the e2e runs never put one on a display. The person's side is played by the app's dev hook
`offstage-mcp --dev-handback <session> --result handed-back|couldnt|status` (dev-signed apps only), which ends a session's
pending handoff as the window's Hand Back or Couldn't Do It would, through the same calls, or reads the handoff and its
history rows. The take-over through the window (its deadline lifted, the reveal's end handing back) is covered by the
unit tests (HumanHandoffsTests, HandoffWiringTests).

The runner turns the system notifications off for the run, so the handoff's notification is withheld, not posted; the
handed-back case checks it is listed for the session and gone after. The idle-sleep case samples `pmset -g assertions`:
no PreventUserIdleSystemSleep for Offstage while a request_human call waits, and one while a navigate runs. The runner's
invariants (no window on a display, no activation, no frontmost change, no sound) are checked around each case as for
every suite.
"""

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from skeleton import ORIGIN, Reply, ensure_fixture_server  # noqa: E402

PAGE = f"{ORIGIN}/nav-target.html"
PROGRESS_TOKEN = "e2e-handoff-progress"
PROGRESS_WAIT = 25  # seconds: the app reports every 15 s while a handoff waits


def open_page(ctx):
    ensure_fixture_server()
    helper = ctx.helper()
    opened = Reply(helper.call("navigate", {"url": PAGE}, timeout=60))
    ctx.expect(not opened.is_error, f"the fixture did not load: {opened.text[:300]}")
    return helper


def handback(ctx, session, result="status"):
    """The dev hook's answer; skips the case in a build without dev hooks."""
    answer = ctx.scenarios.dev_handback(session, result)
    if "dev hooks are disabled" in answer.get("error", ""):
        ctx.skip("the app is not signed for development, so the hand-back hook is off")
    ctx.expect("error" not in answer, f"--dev-handback {result} answered {answer}")
    return answer


def start_handoff(ctx, helper, arguments, meta=None):
    """Sends request_human without waiting for its reply, then waits until the app shows its handoff; returns the request
    id and the pending handoff as the dev hook reads it."""
    params = {"name": "request_human", "arguments": arguments}
    if meta:
        params["_meta"] = meta
    request_id = helper.start_request("tools/call", params)
    deadline = time.monotonic() + 10
    while True:
        answer = handback(ctx, helper.session)
        if answer.get("pending") or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    ctx.expect(answer.get("pending"), f"no handoff began for the call: {answer}")
    return request_id, answer["pending"]


def events(answer):
    return [row.get("event") for row in answer.get("history") or []]


def notification(ctx, session, present, timeout=5):
    """The session's handoff wait in `status --json`, polled until it is listed (or gone); returns it or None."""
    notification_id = f"offstage.handoff.{session}"
    deadline = time.monotonic() + timeout
    while True:
        report = ctx.scenarios.status_report(windows=False) or {}
        waits = ((report.get("app") or {}).get("notifications") or {}).get("waits") or []
        wait = next((w for w in waits if w.get("id") == notification_id), None)
        if (wait is not None) == present or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    ctx.expect((wait is not None) == present, f"the handoff's notification is {'not listed' if present else 'still listed'}")
    return wait


def handoff_handed_back(ctx):
    """The person hands the page back: the call waits with its reason shown (made one line), its notification withheld
    for the run, progress reported for the request's token, and ends with a success that says so and names the page."""
    helper = open_page(ctx)
    started = time.monotonic()
    request_id, pending = start_handoff(
        ctx, helper, {"reason": "Solve the captcha\non the page\u202e", "timeoutMs": 60000}, meta={"progressToken": PROGRESS_TOKEN})
    ctx.record(pending=pending)
    ctx.expect(pending.get("reason") == "Solve the captcha on the page", f"the reason the person sees: {pending.get('reason')!r}")
    ctx.expect(pending.get("taken_over") is False and 40 <= (pending.get("seconds_left") or 0) <= 60,
               f"a handoff nobody took over has its deadline: {pending}")
    wait = notification(ctx, helper.session, present=True)
    ctx.expect(wait.get("kind") == "handoff" and wait.get("session") == helper.session, f"the handoff's wait: {wait}")
    ctx.expect(wait.get("state") == "withheld_for_tests", f"the handoff's notification is {wait.get('state')!r} during a test run")

    deadline = time.monotonic() + PROGRESS_WAIT
    progress = []
    while not progress and time.monotonic() < deadline:
        progress = helper.notifications("notifications/progress")
        time.sleep(0.2)
    ctx.expect(progress, f"no progress notification within {PROGRESS_WAIT} s of waiting")
    first = progress[0][1]
    ctx.record(first_progress=first, seconds_to_first_progress=round(progress[0][0] - started, 1))
    ctx.expect(first.get("progressToken") == PROGRESS_TOKEN, f"progress for another token: {first}")
    ctx.expect(first.get("total") == 60 and 10 <= (first.get("progress") or 0) < 60, f"progress against the limit: {first}")
    ctx.expect(str(first.get("message", "")).startswith("Waiting for the person to take the page over ("), f"{first}")

    ended = handback(ctx, helper.session, "handed-back")
    ctx.expect(ended.get("ended") is True and ended.get("result") == "handed_back" and not ended.get("pending"), f"{ended}")
    ctx.expect(events(ended) == ["requested", "handed_back"], f"the history rows: {ended.get('history')}")
    reply = Reply(helper.wait_for_response(request_id, timeout=15))
    ctx.record(reply=reply.text[:400])
    ctx.expect(not reply.is_error, f"a hand-back is a success: {reply.text[:300]}")
    ctx.expect(reply.outcome.startswith("handed back: the person handed the page back after "), f"{reply.outcome!r}")
    ctx.expect("Read the page before you act" in reply.text and PAGE in reply.text, f"{reply.text[:400]}")
    notification(ctx, helper.session, present=False)
    again = handback(ctx, helper.session, "handed-back")
    ctx.expect(again.get("ended") is False, f"a second hand-back found a handoff: {again}")


def handoff_timed_out(ctx):
    """Nobody takes the page over: the call ends timed out at its limit, raised to the 5 s minimum, and says so."""
    helper = open_page(ctx)
    started = time.monotonic()
    reply = Reply(helper.call("request_human", {"reason": "Approve the sign-in", "timeoutMs": 1000}, timeout=30))
    elapsed = time.monotonic() - started
    ctx.record(seconds=round(elapsed, 2), reply=reply.text[:400])
    ctx.expect(reply.is_error, f"a timeout is an error: {reply.text[:300]}")
    ctx.expect(reply.outcome == "timed out: nobody took the page over within 5 s. Nothing was done.", f"{reply.outcome!r}")
    ctx.expect("timeoutMs raised to 5 s (asked for 1 s)" in reply.text, f"{reply.text[:400]}")
    ctx.expect(4.5 <= elapsed <= 20, f"the call took {elapsed:.1f} s")
    answer = handback(ctx, helper.session)
    ctx.expect(not answer.get("pending") and events(answer) == ["requested", "timed_out"], f"{answer}")


def handoff_canceled(ctx):
    """Claude Code cancels the waiting call: the handoff is taken off at once, its row says canceled, and any reply that
    still comes says canceled."""
    helper = open_page(ctx)
    request_id, _ = start_handoff(ctx, helper, {"reason": "Pick the account", "timeoutMs": 60000})
    helper.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": request_id, "reason": "e2e"}})
    deadline = time.monotonic() + 10
    while True:
        answer = handback(ctx, helper.session)
        if not answer.get("pending") or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    ctx.expect(not answer.get("pending"), f"the canceled call's handoff stayed: {answer}")
    ctx.expect(events(answer) == ["requested", "canceled"], f"the history rows: {answer.get('history')}")
    response = helper.wait_for_response(request_id, timeout=3)
    ctx.record(response=str(response)[:300])
    if response is not None and "result" in response:
        reply = Reply(response)
        ctx.expect(reply.is_error and reply.outcome.startswith("canceled:"), f"the reply after a cancel: {reply.text[:300]}")
    # The session still works: the next handoff begins and ends as usual.
    request_id, _ = start_handoff(ctx, helper, {"reason": "Pick the account", "timeoutMs": 60000})
    handback(ctx, helper.session, "handed-back")
    ctx.expect(not Reply(helper.wait_for_response(request_id, timeout=15)).is_error, "the next handoff did not end handed back")


def idle_sleep_lines(ctx):
    """The power assertions that keep this Mac from idle sleep and that the app holds now, from `pmset -g assertions`."""
    return [line.strip() for line in ctx.scenarios.assertion_lines() if "PreventUserIdleSystemSleep" in line]


def handoff_idle_sleep(ctx):
    """A call waiting for the person lets the Mac idle-sleep; a working call does not (ofs-pqi, ofs-ml8.6). While a
    request_human call waits, `pmset -g assertions` lists no PreventUserIdleSystemSleep for Offstage (the call holds only
    the App Nap activity); once it is handed back, a navigate that takes 3 s holds the assertion while it runs, and it is
    gone again after. App-global: the assertion is the whole process's, so any other session's call would show it."""
    helper = open_page(ctx)
    quiet_deadline = time.monotonic() + 5
    while idle_sleep_lines(ctx) and time.monotonic() < quiet_deadline:
        time.sleep(0.1)
    ctx.expect(not idle_sleep_lines(ctx), f"the assertion held with no call running: {idle_sleep_lines(ctx)}")

    request_id, _ = start_handoff(ctx, helper, {"reason": "Approve the sign-in", "timeoutMs": 60000})
    # The call marks itself waiting before its handoff shows; give the switch of activity a moment to reach powerd.
    shown_at = time.monotonic()
    while idle_sleep_lines(ctx) and time.monotonic() < shown_at + 3:
        time.sleep(0.1)
    ctx.record(seconds_to_release=round(time.monotonic() - shown_at, 2))
    waiting = []
    sample_until = time.monotonic() + 3
    samples = 0
    while time.monotonic() < sample_until:
        waiting += idle_sleep_lines(ctx)
        samples += 1
        time.sleep(0.1)
    ctx.record(samples_while_waiting=samples, held_while_waiting=waiting[:3])
    ctx.expect(not waiting, f"PreventUserIdleSystemSleep held while the call waited for the person: {waiting[:3]}")
    answer = handback(ctx, helper.session)
    ctx.expect(answer.get("pending"), f"the handoff ended while it was sampled: {answer}")

    handback(ctx, helper.session, "handed-back")
    reply = Reply(helper.wait_for_response(request_id, timeout=15))
    ctx.expect(not reply.is_error, f"the hand-back did not end the call: {reply.text[:300]}")

    replies = []
    worker = threading.Thread(
        target=lambda: replies.append(Reply(helper.call("navigate", {"url": f"{ORIGIN}/api/delay?ms=3000"}, timeout=60))),
        daemon=True)
    worker.start()
    working = []
    while worker.is_alive() and not working:
        working = idle_sleep_lines(ctx)
        time.sleep(0.05)
    worker.join(timeout=60)
    ctx.record(held_while_working=working[:1])
    ctx.expect(not worker.is_alive() and replies and not replies[0].is_error,
               f"the slow navigate did not return: {replies[0].text[:300] if replies else 'no reply'}")
    ctx.expect(working, "no PreventUserIdleSystemSleep for Offstage while the navigate ran")
    gone_deadline = time.monotonic() + 3
    while idle_sleep_lines(ctx) and time.monotonic() < gone_deadline:
        time.sleep(0.1)
    ctx.expect(not idle_sleep_lines(ctx), f"the assertion stayed after the navigate: {idle_sleep_lines(ctx)}")


def handoff_couldnt_do_it(ctx):
    """The person presses Couldn't Do It: a result of its own, an error that says not to ask again for the same step."""
    helper = open_page(ctx)
    request_id, _ = start_handoff(ctx, helper, {"reason": "Pass the check", "timeoutMs": 60000})
    ended = handback(ctx, helper.session, "couldnt")
    ctx.expect(ended.get("ended") is True and ended.get("result") == "couldnt_do_it", f"{ended}")
    reply = Reply(helper.wait_for_response(request_id, timeout=15))
    ctx.record(reply=reply.text[:400])
    ctx.expect(reply.is_error, f"couldn't do it is an error: {reply.text[:300]}")
    ctx.expect(reply.outcome.startswith("couldn't do it: the person took the page over but could not do what you asked"),
               f"{reply.outcome!r}")
    ctx.expect("Do not ask again for the same step" in reply.text, f"{reply.text[:400]}")
    ctx.expect(events(ended) == ["requested", "couldnt_do_it"], f"the history rows: {ended.get('history')}")


CASES = {
    "handoff-handed-back": handoff_handed_back,
    "handoff-timed-out": handoff_timed_out,
    "handoff-canceled": handoff_canceled,
    "handoff-couldnt-do-it": handoff_couldnt_do_it,
    "handoff-idle-sleep": handoff_idle_sleep,
}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py). Each reads and ends only its own
# session's handoff, and its notification by the session's id; the idle-sleep case reads the process's power assertions.
SCOPES = {
    "handoff-handed-back": "session-local",
    "handoff-timed-out": "session-local",
    "handoff-canceled": "session-local",
    "handoff-couldnt-do-it": "session-local",
    "handoff-idle-sleep": "app-global: reads the process-wide power assertions, which any other session's call would hold",
}
