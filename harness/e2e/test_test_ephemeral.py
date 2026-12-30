"""Checks that end-to-end helpers keep no logins unless a case asks for them (ofs-5mq.2), without the app: run
`python3 -B -I harness/e2e/test_test_ephemeral.py`. Starts nothing and sends nothing.

The rule lives in `clean_environment` (scripts/e2e/mcp_relay_scenarios.py). Importing that module asks the bundle for its
identifiers, so this test compiles only the function and the variable's name from its source."""

import ast
import os
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCENARIOS = ROOT / "scripts/e2e/mcp_relay_scenarios.py"


def load_clean_environment():
    tree = ast.parse(SCENARIOS.read_text())
    wanted = [node for node in tree.body
              if (isinstance(node, ast.FunctionDef) and node.name == "clean_environment")
              or (isinstance(node, ast.Assign) and any(getattr(target, "id", None) == "TEST_EPHEMERAL" for target in node.targets))]
    namespace = {"os": os}
    exec(compile(ast.Module(body=wanted, type_ignores=[]), str(SCENARIOS), "exec"), namespace)  # noqa: S102 - the repo's own source
    return namespace["clean_environment"], namespace["TEST_EPHEMERAL"]


class TestEphemeralTests(unittest.TestCase):
    def setUp(self):
        self.clean_environment, self.variable = load_clean_environment()

    def test_the_variable_is_the_one_the_helper_reads(self):
        self.assertEqual(self.variable, "OFFSTAGE_TEST_EPHEMERAL")
        hello = (ROOT / "Sources/RelayWire/HelperHello.swift").read_text()
        self.assertIn(f'testEphemeralVariable = "{self.variable}"', hello)

    def test_a_helper_keeps_no_logins_by_default(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            environment = self.clean_environment("e2e-a", "/tmp/project")
        self.assertEqual(environment[self.variable], "1")
        self.assertEqual(environment["CLAUDE_CODE_SESSION_ID"], "e2e-a")

    def test_a_persistent_helper_gets_saved_logins_even_when_the_runner_has_the_variable(self):
        with mock.patch.dict(os.environ, {self.variable: "1", "OFFSTAGE_PROFILE": "leaked"}):
            environment = self.clean_environment("e2e-b", "/tmp/project", persistent=True)
        self.assertNotIn(self.variable, environment)
        self.assertNotIn("OFFSTAGE_PROFILE", environment)

    def test_a_runner_value_other_than_one_never_reaches_a_helper(self):
        with mock.patch.dict(os.environ, {self.variable: "0"}):
            self.assertEqual(self.clean_environment("e2e-c", "/tmp/project")[self.variable], "1")


if __name__ == "__main__":
    unittest.main()
