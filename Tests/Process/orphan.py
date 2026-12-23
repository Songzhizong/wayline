"""Hold the lifetime pipe in a disposable parent, then exit without running cleanup."""
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import time
import uuid

if len(sys.argv) == 4:
    root, port = sys.argv[2:]
    process = subprocess.Popen([str(Path(root) / 'WaylineCore'), 'run'], cwd=root,
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, env={'HOME': root, 'TMPDIR': root})
    data = f"mode: rule\nport: {int(port)}\nrules: ['MATCH,REJECT']\n".encode()
    process.stdin.write(struct.pack('!I', len(data)) + data)
    process.stdin.flush()
    assert b'"ready"' in process.stdout.readline()
    os._exit(0)

os.umask(0o077)
root = Path('/private/tmp') / ('wl-' + str(uuid.uuid4()))
root.mkdir(mode=0o700)
try:
    with socket.socket() as tcp:
        tcp.bind(('127.0.0.1', 0))
        port = tcp.getsockname()[1]
    shutil.copy2(sys.argv[1], root / 'WaylineCore')
    subprocess.run([sys.executable, '-I', __file__, '--parent', str(root), str(port)], check=True, timeout=20)
    for _ in range(100):
        if not root.exists():
            break
        time.sleep(.05)
    assert not root.exists(), 'private run directory survived parent death'
    with socket.socket() as tcp:
        tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tcp.bind(('127.0.0.1', port))
        tcp.listen()
    print('PASS unexpected parent exit releases workspace, listener and socket')
finally:
    if root.exists():
        shutil.rmtree(root)
