"""Negative controls for the loopback host and the full matrix. Run without -O."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import mihomo_baseline as matrix
import run


class StartupTests(unittest.TestCase):
    def launch(self, action, expected="provider_selection", code="provider_selection"):
        with TemporaryDirectory(dir="/private/tmp") as root:
            host = Path(root) / "host"
            host.write_text("#!/bin/sh\n" + f"""echo '{{"event":"failed","code":"{code}"}}'
{action}
""")
            host.chmod(0o700)
            with run.core({}, program=host, failure=expected):
                pass

    def test_failed_event_needs_exit_one(self):
        self.launch("exit 1")
        with self.assertRaisesRegex(run.StartupFailure, "provider_selection"):
            self.launch("exit 1", expected=False)
        for expected in ("provider_selection", False):
            for action in ("exit 0", "exit 2", "kill -TERM $$"):
                with self.subTest(action=action, expected=expected):
                    with self.assertRaisesRegex(AssertionError, "unexpected failed startup exit"):
                        self.launch(action, expected)

    def test_wrong_code_and_race_are_not_expected_failures(self):
        with self.assertRaisesRegex(AssertionError, "wrong"):
            self.launch("exit 1", code="wrong")
        with patch.object(run, "race_check", True):
            with self.assertRaisesRegex(AssertionError, "Go race detector"):
                self.launch("touch race-report.1; exit 1")


class CoverageTests(unittest.TestCase):
    def test_go_passes_cannot_replace_loopback(self):
        full = {"T09/503"}
        for case in matrix.TESTS:
            if case in matrix.REQUIRED:
                full.update(f"{case}/{part}" for part in matrix.REQUIRED[case])
            else:
                full.add(case)
        with patch.object(matrix, "observed", full):
            matrix.check_coverage([])
        for name in ("T09", "HTTP/node", "T18/external_provider", "T19/relay",
                     "T19/static/SERVER", "T19/inline/SeRvEr", "T19/file/exact",
                     "T18/go", "T19/go"):
            with self.subTest(name=name), patch.object(matrix, "observed", full - {name}):
                with self.assertRaisesRegex(SystemExit, "Missing cases: " + name):
                    matrix.check_coverage([])
                with self.assertRaisesRegex(SystemExit, "Missing required cases: " + name):
                    matrix.check_coverage([name.split("/")[0]])


if __name__ == "__main__":
    unittest.main()
