"""Run with python3 -IB Tests/test_signing.py. No access to the real keychain."""
from pathlib import Path
import io
import json
import os
import plistlib
import runpy
import subprocess
import tarfile
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import signing


class SourceArchiveTests(unittest.TestCase):
    def test_notices_keep_licenses_without_source_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "core.tar.gz"
            with tarfile.open(path, "w:gz") as archive:
                for name in ["Go-LICENSE", "vendor/example/LICENSE.md", "vendor/example/NOTICE",
                             "vendor/example/main.go", "compile.sh"]:
                    data = name.encode()
                    entry = tarfile.TarInfo("WaylineCore-source/WaylineCore/" + name)
                    entry.size = len(data)
                    archive.addfile(entry, io.BytesIO(data))
            script = Path(signing.__file__).with_name("core-notices.py")
            notices = subprocess.check_output([sys.executable, "-I", script, path], text=True)
            for expected in ["Go-LICENSE", "vendor/example/LICENSE.md", "vendor/example/NOTICE"]:
                self.assertIn(expected, notices)
            self.assertNotIn("main.go", notices)
            self.assertNotIn("compile.sh", notices)


class ReleasePlanTests(unittest.TestCase):
    def setUp(self):
        self.plan = runpy.run_path(str(Path(signing.__file__).with_name("release-plan.py")))["plan"]

    def test_token_only_sent_to_latest_release_via_stdin(self):
        release = runpy.run_path(str(Path(signing.__file__).with_name("release-baseline.py")))
        with patch.dict(os.environ, {"GITHUB_TOKEN": "example-token"}), patch("subprocess.check_output") as run:
            run.return_value = b'{"tag_name":"v0.3.0","draft":false,"prerelease":false}'
            release["latest_release"]()
            command = run.call_args.args[0]
            self.assertEqual(command[-3:], ["--header", "@-", release["LATEST_RELEASE"]])
            self.assertNotIn("example-token", str(command))
            self.assertEqual(run.call_args.kwargs["input"], b"Authorization: Bearer example-token\n")
            self.assertNotIn("GITHUB_TOKEN", run.call_args.kwargs["env"])
            release["curl"]("--output", "baseline.dmg", "https://example.org/baseline.dmg")
            self.assertIsNone(run.call_args.kwargs["input"])
            self.assertNotIn("GITHUB_TOKEN", run.call_args.kwargs["env"])
            del os.environ["GITHUB_TOKEN"]
            release["latest_release"]()
            self.assertIsNone(run.call_args.kwargs["input"])
            self.assertNotIn("--header", run.call_args.args[0])

    def test_prepare_uses_public_build_and_is_idempotent(self):
        script = Path(signing.__file__).with_name("release-baseline.py")
        release = runpy.run_path(str(script))
        latest = {"tag_name": "v0.3.0", "draft": False, "prerelease": False, "assets": []}
        info = {"CFBundleShortVersionString": "0.3.0", "CFBundleVersion": "21"}

        def fetch(url):
            if url.endswith("/releases/latest"):
                return json.dumps(latest)
            self.assertTrue(url.endswith("/refs/tags/v0.3.0/Configuration/CommandLineInfo.plist"))
            return plistlib.dumps(info)

        with patch.dict(release["latest_release"].__globals__, {"curl": fetch}):
            tag = release["latest_release"]()["tag_name"]
            build = release["tagged_build"](tag)
            info["CFBundleShortVersionString"] = "0.2.1"
            with self.assertRaises(SystemExit):
                release["tagged_build"](tag)
        version = tag[1:]
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            plist = directory / "CommandLineInfo.plist"
            config = directory / "Base.xcconfig"
            for path in (plist, config):
                path.write_bytes((script.parents[1] / "Configuration" / path.name).read_bytes())
            for _ in range(2):
                release["prepare"]("0.4.0", version, build, directory)
                info = plistlib.loads(plist.read_bytes())
                self.assertEqual(info["CFBundleShortVersionString"], "0.4.0")
                self.assertEqual(info["CFBundleVersion"], "22")
                self.assertIn("MARKETING_VERSION = 0.4.0", config.read_text().splitlines())
                self.assertIn("CURRENT_PROJECT_VERSION = 22", config.read_text().splitlines())

    def test_baseline_images_accept_both_names_and_reject_ambiguity(self):
        images = runpy.run_path(str(Path(signing.__file__).with_name("release-baseline.py")))["baseline_images"]
        for suffix in ("-21", ""):
            assets = [{"name": f"Wayline-0.3.0{suffix}-{chip}.dmg"} for chip in ["Intel", "Apple-Silicon"]]
            release = {"tag_name": "v0.3.0", "assets": assets + [{"name": assets[0]["name"] + ".sha256"}]}
            self.assertEqual(images(release), assets)
            release["assets"].append({"name": "Wayline-0.3.0-22-Intel.dmg"})
            with self.assertRaises(SystemExit):
                images(release)

    def test_first_rotation_is_shared_by_push_and_manual_retry(self):
        for event, ref in [("push", "tags/v0.1.6"), ("workflow_dispatch", "tags/v0.1.6"),
                           ("workflow_dispatch", "heads/main")]:
            self.assertEqual(self.plan(event, "refs/" + ref, "main", "0.1.6", "18"),
                             ("v0.1.6", True))

    def test_later_tags_keep_the_signer_on_push_and_retry(self):
        for event in ("push", "workflow_dispatch"):
            self.assertEqual(self.plan(event, "refs/tags/v0.1.10", "main", "0.1.10", "22"),
                             ("v0.1.10", False))

    def test_unrelated_refs_do_not_authorize_signing(self):
        for event, ref in [("push", "heads/main"), ("push", "tags/v0.1.7"), ("push", "tags/v0.1.6-rc1"),
                           ("workflow_dispatch", "heads/topic"), ("pull_request", "tags/v0.1.6")]:
            with self.assertRaises(SystemExit):
                self.plan(event, "refs/" + ref, "main", "0.1.6", "18")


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

    def test_release_keychain_is_separate_from_local_state(self):
        pin = "A" * 40
        env = {"WAYLINE_RELEASE_KEYCHAIN": "temporary", "WAYLINE_BUILD_IDENTITY": pin}
        with tempfile.TemporaryDirectory() as tmp, patch.object(signing, "STATE", Path(tmp)), \
                patch.dict(signing.os.environ, env), patch.object(sys, "stdout", io.StringIO()) as printed, \
                patch.object(sys, "argv", ["signing.py", "--initialize", "--release"]):
            self.inventory.return_value = ({pin}, {pin: True})
            signing.main()
            self.inventory.assert_called_once_with("Wayline Release Signing", ("temporary",))
            self.assertEqual(printed.getvalue(), pin + "\n")
            for identities in [(set(), {}), ({pin}, {pin: False}), ({pin, "B"}, {pin: True})]:
                self.inventory.return_value = identities
                with self.assertRaises(SystemExit):
                    signing.main()
            self.assertEqual(list(Path(tmp).iterdir()), [])
        self.create_identity.assert_not_called()

    def test_release_must_increase_both_versions(self):
        check = runpy.run_path(str(Path(signing.__file__).with_name("release-baseline.py")))["check_upgrade"]
        def validate(version, build):
            check({"CFBundleShortVersionString": version, "CFBundleVersion": build}, "0.1.9", "19")

        validate("0.1.10", "20")
        for version, build in [("0.1.9", "20"), ("0.1.8", "20"), ("0.2.0", "19"), ("0.2.0", "18"), ("0.2.0", "21")]:
            with self.assertRaises(SystemExit):
                validate(version, build)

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
