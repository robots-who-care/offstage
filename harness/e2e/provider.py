"""The run's credential provider (ofs-57v.3): keeps the app on the provider `--provider` names.

`--provider fixture` (the default) switches the app to the fixture provider at the start of the run, through the dev hook
`offstage-mcp --dev-credential-provider fixture` (dev-signed apps whose build carries the fixture provider: scripts/swiftpm.zsh
builds), and puts 1Password back at the end. The selection lives in the app's memory, so a new app process (a case quit the app
and launchd started it again) starts on 1Password: before each case the runner reads the app's pid and switches again when it
changed. A build without the fixture provider (the formula's) or a signature that refuses dev hooks makes the start fail with the
app's reason, so such a run never reaches 1Password by mistake.

`--provider 1password` sends nothing, except to an app that an earlier run (one that was killed before its end) left on the
fixture provider: that app is put back on 1Password first, so an attended 1Password run is never judged on fixture data.

Every switch, with the app's answer, goes into the report (`provider_switches`).
"""

FIXTURE = "fixture"
ONEPASSWORD = "1password"


class ProviderSwitch:
    """`select(name)` sends the dev hook and returns the app's JSON answer (a dict, `{"error": ...}` on failure); `status()`
    returns `offstage-mcp status --json` as a dict, or None; `pid()` returns the app's launchd pid without starting it, or
    None when it is not running."""

    def __init__(self, wanted, select, status, pid):
        self.wanted = wanted
        self._select = select
        self._status = status
        self._pid = pid
        # The app process the run switched to the fixture provider, so a restarted one is noticed and a new one left alone;
        # None with `switched` set means the pid could not be read (no launchd label), and every case switches again.
        self.switched_pid = None
        self.switched = False
        self.events = []

    def start(self):
        """At the start of the run. Returns "" or the problem; a problem means the run cannot use the provider it names."""
        if self.wanted == FIXTURE:
            return self._switch(FIXTURE, "start of the run")
        report = self._status() or {}
        current = ((report.get("app") or {}).get("credentials") or {}).get("provider")
        if current == FIXTURE:
            return self._switch(ONEPASSWORD, "the app was still on the fixture provider from an earlier run")
        return ""

    def before_case(self):
        """Before each case, with `--provider fixture`: switches again when the app's process is not the one switched (it
        restarted). Reads only the pid otherwise. Returns "" or the problem."""
        if self.wanted != FIXTURE:
            return ""
        pid = self._pid()
        if pid is not None and pid == self.switched_pid:
            return ""
        if self.switched_pid is not None:
            why = "the app restarted"
        else:
            why = "the app's pid cannot be read" if self.switched else "start of the run"
        return self._switch(FIXTURE, why)

    def finish(self):
        """At the end of the run: puts 1Password back in the process the run switched. An app that is not running, or a
        process the run did not switch, is on 1Password already and is left alone (asking it would start it). When no pid
        could be read at all, it sends 1password anyway. Returns "" or the problem."""
        if self.wanted != FIXTURE or not self.switched:
            return ""
        if self.switched_pid is not None:
            pid = self._pid()
            if pid is None or pid != self.switched_pid:
                self.switched, self.switched_pid = False, None
                return ""
        return self._switch(ONEPASSWORD, "end of the run")

    def _switch(self, name, why):
        answer = self._select(name)
        self.events.append({"to": name, "why": why, "answer": answer})
        if not isinstance(answer, dict) or "error" in answer or answer.get("provider") != name:
            reason = answer.get("error", answer) if isinstance(answer, dict) else answer
            return f"the app did not switch to the {name} credential provider: {reason}"
        # The app is on `name` now, ready or not. This is recorded before the readiness check, so that a fixture provider
        # that switched but is not ready (creds.json missing, or its marker wrong) still gets 1password put back by finish().
        self.switched = name == FIXTURE
        self.switched_pid = self._pid() if name == FIXTURE else None
        if name == FIXTURE and answer.get("state") != "ready":
            detail = answer.get("detail") or answer.get("state")
            return f"the fixture provider is not ready: {detail}"
        return ""

    def summary(self):
        """One line for the text report, or "" when nothing was switched."""
        if not self.events:
            return ""
        switches = ", ".join(f"{event['to']} ({event['why']})" for event in self.events)
        return f"provider: {self.wanted}; switches through the app's dev-credential-provider hook: {switches}"
