"""Checks that every e2e case says how it may run under harness/e2e.zsh --parallel (ofs-2vk), and how
harness/e2e/scopes.py plans a suite's steps: run `python3 -B -I harness/e2e/test_scopes.py`. Loads the suite files (which
starts nothing) and reads their source; starts nothing."""

import ast
import inspect
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import runner  # noqa: E402
import scopes  # noqa: E402
from scopes import GLOBAL, LOCAL, Planned  # noqa: E402

SUITES = HERE.parent / "suites"

# What a case's code does that reaches past its own sessions. A case whose function, or a function of its suite file that
# it calls, holds one of these must be app-global. The list is a floor, not the definition: a case can be app-global for
# a reason no marker shows (a bound that load would break, a footprint).
APP_WIDE_MARKERS = {
    "dev_pause(": "pauses every session",
    "app_will_quit": "quits the app",
    "dev_quit": "quits the app",
    "cookie_quit_run": "quits the app",
    "--dev-icon-state": "forces the menu bar icon",
    "icon_state": "reads the menu bar icon",
    '["counters"]': "reads the app's counters",
    "--dev-end-session": "ends a session",
    "dev_forget_profile_store": "ends a session and forgets its profile's store",
    "dev_credential_provider": "switches the credential provider",
    "app_log(": "reads the app's log",
    "listed_windows": "counts the app's windows",
    "windows=True": "lists the app's windows",
    'run("sessions"': "lists every session",
    "lsappinfo": "reads the app's Dock state",
    '"passkeys"': "reads the app's passkey listing",
}


def suite_modules():
    return {path.stem: runner.load_suite(SUITES, path.stem) for path in sorted(SUITES.glob("*.py"))}


def reachable_source(module, function):
    """The source of `function` and of every function of its module it calls by name, transitively."""
    names = {name for name, value in vars(module).items() if inspect.isfunction(value) and value.__module__ == module.__name__}
    seen, pending, sources = set(), [function], []
    while pending:
        current = pending.pop()
        if current.__name__ in seen:
            continue
        seen.add(current.__name__)
        source = inspect.getsource(current)
        sources.append(source)
        for node in ast.walk(ast.parse(source.strip() if source.startswith((" ", "\t")) else source)):
            if isinstance(node, ast.Name) and node.id in names and node.id not in seen:
                pending.append(vars(module)[node.id])
    return "\n".join(sources)


class EveryCaseIsClassified(unittest.TestCase):
    def test_every_suite_file_classifies_each_case_it_implements(self):
        modules = suite_modules()
        self.assertTrue({"act", "credentials", "skeleton", "tools-power", "persistence"} <= set(modules), sorted(modules))
        for name, module in modules.items():
            with self.subTest(suite=name):
                self.assertEqual(scopes.problems(dict(module.CASES), getattr(module, "SCOPES", None)), [])

    def test_a_case_that_reaches_past_its_sessions_is_app_global(self):
        for name, module in suite_modules().items():
            for case_id, function in module.CASES.items():
                if function is None:
                    continue
                source = reachable_source(module, function)
                found = sorted({why for marker, why in APP_WIDE_MARKERS.items() if marker in source})
                if found:
                    with self.subTest(case=f"{name}/{case_id}"):
                        self.assertEqual(scopes.scope_of(module.SCOPES, case_id), GLOBAL, f"the case {', '.join(found)}")

    def test_the_verification_suites_have_session_local_cases_to_share(self):
        # Without session-local cases --parallel has nothing to run at once; the act suite is most of the pass.
        modules = suite_modules()
        act = [case_id for case_id in modules["act"].CASES if scopes.scope_of(modules["act"].SCOPES, case_id) == LOCAL]
        self.assertGreater(len(act), 25)
        self.assertEqual(scopes.scope_of(modules["act"].SCOPES, "pause-all-sessions"), GLOBAL)
        for case_id in modules["persistence"].CASES:
            self.assertEqual(scopes.scope_of(modules["persistence"].SCOPES, case_id), GLOBAL, case_id)


class Entries(unittest.TestCase):
    def test_the_two_forms(self):
        self.assertEqual(scopes.parse("session-local"), (LOCAL, ""))
        self.assertEqual(scopes.parse("app-global: quits the app"), (GLOBAL, "quits the app"))
        for bad in ("app-global", "app-global: ", "local", "", None, ("session-local",)):
            with self.subTest(entry=bad):
                with self.assertRaises(ValueError):
                    scopes.parse(bad)

    def test_an_unclassified_or_malformed_case_runs_alone(self):
        table = {"a": "session-local", "b": "app-global: pauses", "c": "sometimes"}
        self.assertEqual([scopes.scope_of(table, case) for case in ("a", "b", "c", "d")], [LOCAL, GLOBAL, GLOBAL, GLOBAL])
        self.assertEqual(scopes.scope_of(None, "a"), GLOBAL)

    def test_problems_name_each_gap(self):
        cases = {"a": print, "b": print, "c": None}
        self.assertEqual(scopes.problems(cases, {"a": "session-local", "b": "app-global: x"}), [])
        self.assertEqual(scopes.problems(cases, {"a": "session-local"}), ["b: not classified"])
        self.assertEqual(scopes.problems(cases, {"a": "session-local", "b": "local", "z": "session-local"}),
                         [f"b: a SCOPES entry is 'session-local' or 'app-global: <why>', not 'local'",
                          "z: classified, but CASES has no such case"])
        self.assertEqual(scopes.problems(cases, None), ["the suite has no SCOPES table"])
        self.assertEqual(scopes.problems({"c": None}, None), [])


def planned(spec):
    """Planned cases from "a b G c": lower case session-local, upper case app-global."""
    return [Planned("demo", name, GLOBAL if name.isupper() else LOCAL) for name in spec.split()]


def shape(steps):
    return [" ".join(case.id for case in step) for step in steps]


class Planning(unittest.TestCase):
    def test_without_parallel_every_case_is_a_step_of_its_own(self):
        self.assertEqual(shape(scopes.plan(planned("a b G c"), 1)), ["a", "b", "G", "c"])

    def test_session_local_cases_are_grouped_and_app_global_ones_run_alone_in_order(self):
        self.assertEqual(shape(scopes.plan(planned("a b c d e G f g H"), 2)), ["a b", "c d", "e", "G", "f g", "H"])
        self.assertEqual(shape(scopes.plan(planned("a b c d e G f g H"), 3)), ["a b c", "d e", "G", "f g", "H"])
        self.assertEqual(shape(scopes.plan(planned("G H"), 3)), ["G", "H"])

    def test_known_seconds_group_the_slowest_together(self):
        durations = {"demo/a": 1, "demo/b": 22, "demo/c": 2, "demo/d": 10, "demo/G": 50}
        # Slowest first within each run of session-local cases; e, unknown, keeps its place after the known ones.
        self.assertEqual(shape(scopes.plan(planned("a b e c d G"), 2, durations)), ["b d", "c a", "e", "G"])
        self.assertEqual(shape(scopes.plan(planned("a b e c d G"), 1, durations)), ["a", "b", "e", "c", "d", "G"])

    def test_every_case_is_planned_once(self):
        cases = planned("a b c G d e f g h H i")
        for width in range(1, 6):
            steps = scopes.plan(cases, width)
            self.assertEqual(sorted(case.id for step in steps for case in step), sorted(case.id for case in cases))
            self.assertTrue(all(len(step) <= width for step in steps))
            self.assertTrue(all(len(step) == 1 for step in steps if any(case.scope == GLOBAL for case in step)))


if __name__ == "__main__":
    unittest.main()
