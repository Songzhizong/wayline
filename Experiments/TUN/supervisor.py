"""Ordinary-user process supervisor for the temporary, signed Helper only."""
import os
from pathlib import Path
import signal
import socket
import stat
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from live import SUDO, snapshot


def supervise(session, port):
    if os.geteuid() == 0:
        return 77
    stage = Path.cwd()
    if stage.parent != Path("/private/var/run") or not stage.name.startswith("tunlab."):
        return 77
    directory, helper = stage.stat(), (stage / "creator").lstat()
    if (directory.st_uid or helper.st_uid or directory.st_mode & 0o022 or
            not stat.S_ISREG(helper.st_mode) or helper.st_mode & 0o022):
        return 77
    before = set(socket.if_nameindex())
    baseline = snapshot()
    status = subprocess.call([*SUDO, "./creator", session, "LAB", port])
    if status not in (-signal.SIGKILL, 128 + signal.SIGKILL):
        return 1
    # Delay the restart to distinguish holder cleanup from startup recovery.
    detached = False
    try:
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            if set(socket.if_nameindex()) == before and snapshot() == baseline:
                detached = True
                break
            time.sleep(0.02)
    finally:
        # Re-exec the same protected Helper even if the observer fails.
        restarted = subprocess.call([*SUDO, "./creator", "--restart", session])
    if detached and restarted == 0:
        print("DETACHED BEFORE RESTART", file=sys.stderr)
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(supervise(*sys.argv[1:]))
