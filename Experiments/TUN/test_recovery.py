"""Exercise the standalone binary as separate processes, never as root."""
import fcntl
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import uuid

BIN = Path(__file__).resolve().parent / ".build"


class Recovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=BIN)
        self.addCleanup(tmp.cleanup)
        self.cwd = Path(tmp.name)
        self.state = self.cwd / "state"
        self.state.mkdir(mode=0o700)
        self.record = self.state / "session"
        self.session = str(uuid.uuid4())

    def invoke(self, code, session=None, action="--recover", tool="probe"):
        result = subprocess.run([BIN / tool, action, session or self.session],
                                cwd=self.cwd, capture_output=True, timeout=3)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)

    def prepare(self):
        subprocess.run([BIN / "holder", self.session, "exit"], cwd=self.cwd,
                       timeout=3, check=True)

    def hold(self, mode):
        child = subprocess.Popen([BIN / "holder", self.session, mode], cwd=self.cwd,
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(child.__exit__, None, None, None)
        self.addCleanup(lambda: child.kill() if child.poll() is None else None)
        self.assertEqual(child.stdout.readline(), b"ready\n")
        return child

    def test_empty_and_unprivileged(self):
        self.invoke(0)
        self.state.rmdir()
        self.invoke(0)
        self.assertFalse(self.state.exists())
        self.invoke(64, "invalid")
        self.invoke(77, tool="recover")

    def test_revocation(self):
        owner = self.hold("wait")
        before = self.record.read_bytes()
        self.invoke(3, action="--check")
        self.invoke(2, str(uuid.uuid4()))
        self.assertEqual(self.record.read_bytes(), before)
        self.assertIsNone(owner.poll())
        self.invoke(0)
        self.assertEqual(owner.wait(timeout=2), 0)
        self.assertFalse(self.record.exists())
        self.invoke(0)

    def test_timeout_and_retry(self):
        owner = self.hold("stall")
        self.invoke(3)
        self.assertEqual(self.record.read_bytes()[0], 1)
        owner.stdin.write(b"x")
        owner.stdin.flush()
        self.assertEqual(owner.wait(timeout=2), 0)
        self.invoke(0)
        self.assertFalse(self.record.exists())

    def test_after_exit_and_stale_session(self):
        self.prepare()
        old = self.session
        self.invoke(0)
        self.session = str(uuid.uuid4())
        self.prepare()
        self.invoke(2, old)
        self.assertEqual(self.record.read_bytes()[0], 0)
        self.invoke(0)

    def test_residual_or_unknown(self):
        for name in ("reuse", "host", "attached", "unreadable"):
            with self.subTest(name=name):
                self.prepare()
                marker = self.cwd / name
                marker.touch()
                self.invoke(1 if name == "unreadable" else 3)
                self.assertEqual(self.record.read_bytes()[0], 1)
                marker.unlink()
                self.invoke(0)
                self.assertFalse(self.record.exists())

    def test_address_residual_on_other_interface(self):
        self.prepare()
        marker = self.cwd / "prefix"
        marker.touch()
        self.invoke(0)  # The bare session never owned this prefix.
        self.prepare()
        data = bytearray(self.record.read_bytes())
        data[1] = 2
        self.record.write_bytes(data)
        self.invoke(3)
        self.assertTrue(self.record.exists())
        marker.unlink()
        self.invoke(0)

    def test_unsafe_journal(self):
        self.prepare()
        before = self.record.read_bytes()
        self.state.chmod(0o755)
        self.invoke(1)
        self.state.chmod(0o700)
        self.record.chmod(0o644)
        self.invoke(1)
        self.record.chmod(0o600)
        directory = os.open(self.state, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(directory, fcntl.LOCK_EX)
            self.invoke(1)
        finally:
            os.close(directory)
        other = self.cwd / "other"
        os.link(self.record, other)
        self.invoke(1)
        self.record.unlink()
        self.record.symlink_to(other)
        self.invoke(1)
        self.assertEqual(other.read_bytes(), before)
        self.record.unlink()
        for data in (before[:-1], before + b"x", b"\x00\xff" + before[2:]):
            self.record.write_bytes(data)
            self.invoke(1)
            self.assertEqual(self.record.read_bytes(), data)


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main(verbosity=2)
