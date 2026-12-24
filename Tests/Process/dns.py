"""Signed sibling processes. Only synthetic names and loopback traffic."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading


class Upstream(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(4)
        length, = struct.unpack("!H", self.rfile.read(2))
        query = self.rfile.read(length)
        assert query[12:].startswith(b"\x03www\x07example\x03org\0")
        # Single A record with a compressed owner, dropping any EDNS options.
        question = query[12:query.index(b"\0", 12) + 5]
        reply = query[:2] + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0) + question
        reply += struct.pack("!HHHIH", 0xc00c, 1, 1, 30, 4) + socket.inet_aton("192.0.2.8")
        self.server.count += 1
        self.wfile.write(struct.pack("!H", len(reply)) + reply)


@contextmanager
def child(mode):
    with tempfile.TemporaryDirectory(dir=root) as work:
        env = {"HOME":work, "TMPDIR":work, "WAYLINE_DNS_DIR":root}
        with subprocess.Popen([str(Path(sys.argv[1]).resolve()), mode], cwd=work, env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            try:
                yield proc
            finally:
                proc.stdin.close()
                assert proc.wait(10) == 0


def command(proc, data):
    proc.stdin.write(data)
    proc.stdin.flush()
    assert select.select([proc.stdout], [], [], 10)[0]
    return json.loads(proc.stdout.readline())


def probe(route):
    address = "127.0.0.1:%d" % upstream.server_address[1]
    server = dict(id="local", transport="TCP", address=address, route="main", enabled=True)
    req = dict(op="probe", kind="A", domain="www.example.org", routes={"main":route}, version=version, tests=[server])
    with child("dns") as dns:
        return command(dns, json.dumps(req).encode() + b"\n")["Records"][0]["Address"]


with tempfile.TemporaryDirectory(dir="/private/tmp") as root, socketserver.TCPServer(("127.0.0.1", 0), Upstream) as upstream:
    upstream.count = 0
    threading.Thread(target=upstream.serve_forever, daemon=True).start()
    with socket.socket() as inbound:
        inbound.bind(("127.0.0.1", 0))
        port = inbound.getsockname()[1]
    yaml = f"""
mode: rule
port: {port}
allow-lan: false
bind-address: 127.0.0.1
proxy-groups:
  - {{name: wl_group, type: select, proxies: [DIRECT, REJECT], default-selected: DIRECT, empty-fallback: REJECT}}
rules: ["MATCH,REJECT"]
""".encode()
    with child("run") as runtime:
        assert command(runtime, struct.pack("!I", len(yaml)) + yaml)["event"] == "ready"
        version = os.readlink(Path(root) / "dns-version")
        assert probe("wl_group") == "192.0.2.8"
        assert not probe("REJECT")
        assert not probe("missing")
    assert not probe("wl_group")
    assert upstream.count == 1
    upstream.shutdown()
    print("PASS signed DNS linked outlet, rejected, missing and stopped proxy")
