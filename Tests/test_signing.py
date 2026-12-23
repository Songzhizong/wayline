"""Run with python3 -IB Tests/test_signing.py. No access to the real keychain."""
from pathlib import Path
import io
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import signing


class SigningTests(unittest.TestCase):
    def setUp(self):
        for name in ("inventory", "create_identity"):
            mock = patch.object(signing, name)
            setattr(self, name, mock.start())
            self.addCleanup(mock.stop)

    def test_first_build_checks_import(self):
        self.inventory.side_effect = [(set(), {}), ({"A"}, {"A": True})]
        self.create_identity.return_value = "A"
        self.assertEqual(signing.resolve(None, True), "A")
        self.create_identity.assert_called_once_with()

    def test_existing_identity(self):
        self.inventory.return_value = ({"A"}, {"A": True})
        self.assertEqual(signing.resolve(None, True), "A")
        self.create_identity.assert_not_called()

    def test_selection_required_for_duplicates(self):
        self.inventory.return_value = ({"A", "B"}, {"A": True, "B": True})
        with self.assertRaises(SystemExit):
            signing.resolve(None, True)
        self.assertEqual(signing.resolve("B", True), "B")
        self.create_identity.assert_not_called()

    def test_saved_selection_is_reused(self):
        self.inventory.return_value = ({"A", "B"}, {"A": True, "B": True})
        with tempfile.TemporaryDirectory() as tmp, patch.object(signing, "STATE", Path(tmp)), \
                patch.object(sys, "stdout", io.StringIO()) as printed, \
                patch.dict(signing.os.environ, {"WAYLINE_BUILD_IDENTITY": ""}):
            with patch.object(sys, "argv", ["signing.py", "--select", "b"]):
                signing.main()
            with patch.object(sys, "argv", ["signing.py", "--initialize"]):
                signing.main()
                with patch.dict(signing.os.environ, {"WAYLINE_BUILD_IDENTITY": "A"}):
                    with self.assertRaises(SystemExit):
                        signing.main()
            self.assertEqual(printed.getvalue(), "B\nB\n")
            self.assertEqual((Path(tmp) / "identity").stat().st_mode & 0o777, 0o600)
        self.create_identity.assert_not_called()

    def test_release_pin_survives_development_identity_change(self):
        self.inventory.return_value = ({"A", "B"}, {"A": True, "B": True})
        with tempfile.TemporaryDirectory() as tmp, patch.object(signing, "STATE", Path(tmp)), \
                patch.object(sys, "stdout", io.StringIO()), \
                patch.dict(signing.os.environ, {"WAYLINE_BUILD_IDENTITY": ""}):
            with patch.object(sys, "argv", ["signing.py", "--release", "--select", "A"]):
                signing.main()
                signing.main()
            with patch.object(sys, "argv", ["signing.py", "--select", "B"]):
                signing.main()
            with patch.object(sys, "argv", ["signing.py", "--release"]):
                with self.assertRaisesRegex(SystemExit, "发布身份"):
                    signing.main()
            self.assertEqual((Path(tmp) / "release-identity").read_text().strip(), "A")
        self.create_identity.assert_not_called()

    def test_no_silent_replacement(self):
        for matches, certs, pin, initialize in [
            (set(), {}, None, False),
            (set(), {}, "A", True),
            (set(), {"A": True}, None, True),
            ({"B"}, {"B": True}, "A", True),
            ({"A"}, {"A": False}, "A", True),
        ]:
            self.inventory.return_value = (matches, certs)
            with self.assertRaises(SystemExit):
                signing.resolve(pin, initialize)
        self.create_identity.assert_not_called()


if __name__ == "__main__":
    unittest.main()
