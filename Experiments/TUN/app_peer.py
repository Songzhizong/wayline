"""Unprivileged application lifetime stand-in. stdout is the Helper control pipe."""
import os
import sys
import select

if __name__ == "__main__":
    if os.geteuid() == 0:
        sys.exit(77)
    if sys.argv[1:] == ["renew"]:
        while not select.select([0], [], [], 0.25)[0]:
            os.write(1, b"P")
    command = os.read(0, 1)
    if command == b"K":
        os.write(1, command)
    elif command == b"H":
        os.write(1, command)
    elif command == b"S":
        pass  # stop heartbeats without notifying or closing the Helper pipe
    elif command == b"D":
        os.close(1)
    else:
        sys.exit(64)
    # The test driver keeps this pipe open to prove the process survived.
    os.read(0, 1)
