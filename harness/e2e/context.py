"""What a case sees: helper sessions, the forced route and provider, and the ways a case ends."""


class CaseFailure(AssertionError):
    """A check in a case did not hold."""


class CaseSkipped(Exception):
    """A case chose not to run. A skipped required case fails the run."""


# The runner's --route names and the app's (`offstage-mcp --dev-input-route`): the script route is "js" on the command line.
APP_ROUTES = {"spi": "spi", "nsevent": "nsevent", "js": "script"}


class Context:
    """Passed to every case function. Owns the helpers the case starts and stops them afterward."""

    def __init__(self, scenarios, route=None, provider="fixture", on_app_will_quit=None, ensure_provider=None):
        self.scenarios = scenarios  # scripts/e2e/mcp_relay_scenarios, the shared client code
        self.route = route
        # The run's credential provider, "fixture" or "1password" (ofs-57v.3). The runner has already switched the app to it
        # before the case starts (harness/e2e/provider.py).
        self.provider = provider
        self._helpers = []
        self._on_app_will_quit = on_app_will_quit
        self._ensure_provider = ensure_provider
        # The app's answer to each route pin this case set, one per helper session (ofs-5uz.3).
        self.route_pins = []
        # What the case measured, by name, for its result (`record`).
        self.measurements = {}

    def helper(self, handshake=True, session=None, persistent=False, arguments=()):
        """A new relay helper, as Claude Code starts one. It gets its own session id unless `session`
        names one, which is how a case plays Claude Code reconnecting to the same session. With a
        forced route, the session's input route is pinned right after the handshake (the app's dev hook
        `dev-input-route`, ofs-5uz.3): its actions take that route alone, with no fallthrough; for
        nsevent the interaction SPI is treated as missing too, so nothing can reach the SPI route.

        Its session keeps no logins (OFFSTAGE_TEST_EPHEMERAL=1, ofs-5mq.2) unless `persistent`, for a case that tests
        saved logins on purpose and removes the profile's store itself. `arguments` are the relay's own (`--profile`)."""
        helper = self.scenarios.Helper(session=session, persistent=persistent, arguments=arguments)
        self._helpers.append(helper)
        if handshake:
            self.expect(helper.handshake() is not None, "initialize was not answered")
            if self.route:
                self.pin_route(helper.session)
        return helper

    @property
    def helpers(self):
        """The helpers this case started that are not stopped yet."""
        return list(self._helpers)

    def pin_route(self, session):
        route = APP_ROUTES[self.route]
        missing = ["_performInteraction:"] if route == "nsevent" else []
        answer = self.scenarios.dev_input_route(session, route, missing)
        self.route_pins.append({"route": route, "missing": missing, "answer": answer})
        self.expect("error" not in answer and answer.get("route") == route,
                    f"the app refused the {route} route pin: {answer.get('error', answer)}")

    def app_will_quit(self):
        """A case that is about to quit the app (a dev hook, a SIGTERM) calls this right before each quit. The runner
        reads the app's counters and notes its pid, because the next process starts its counters at 0; without it the
        runner fails the case when it finds the app restarted (harness/e2e/invariants.py, `CounterSegments`). Safe to
        pass as a callback (`before_quit=ctx.app_will_quit`); does nothing when the app is not running."""
        if self._on_app_will_quit:
            self._on_app_will_quit()

    def ensure_provider(self):
        """A case that restarted the app and then needs credentials calls this: the app keeps its credential provider in
        memory, so a new process starts on 1password, and with `--provider fixture` this switches it to the fixture provider
        again (the runner does it before every case by itself). Fails the case when the app refuses."""
        if self._ensure_provider:
            problem = self._ensure_provider()
            self.expect(not problem, f"--provider {self.provider}: {problem}")

    def record(self, **values):
        """Adds measurements to the case's result (`measurements` in --json, one line in the text output), whether it
        passes or fails. Values must be JSON-serializable."""
        self.measurements.update(values)

    @staticmethod
    def expect(condition, message):
        if not condition:
            raise CaseFailure(message)

    @staticmethod
    def skip(reason):
        raise CaseSkipped(reason)

    def close(self):
        """Stops the case's helpers. On --route nsevent each helper's session is first put back to hidden hosting (the dev
        hook): a session outlives its helper, and the cases make pages live there (NSEvents go only to a page's own host
        window), so without this its parked window would stay for the next case to count (ofs-5uz.17)."""
        for helper in self._helpers:
            if self.route == "nsevent" and helper.session:
                try:
                    self.scenarios.dev_hosting(helper.session, "hidden")
                except Exception:  # noqa: BLE001 - best effort: the helper is stopped either way
                    pass
            helper.stop()
        self._helpers = []
