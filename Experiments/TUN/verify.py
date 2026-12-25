"""Offline SOCKS5 fixture and synthetic route recovery. No OS route operations."""
import json
import os
import secrets
import socket
import socketserver
import struct
import subprocess
import sys
import unittest
from collections import Counter
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from select import select
from threading import Thread

LOCAL = "127.0.0.1"
TARGET = b"\x01" + socket.inet_aton("192.0.2.12") + struct.pack("!H", 7443)
SECOND = b"\x01" + socket.inet_aton("198.51.100.12") + TARGET[-2:]
EMPTY = b"\x01" + bytes(6)
TIMEOUT = 3


def read(sock, size):
    result = bytearray()
    while len(result) < size:
        chunk = sock.recv(size - len(result))
        if not chunk:
            raise EOFError
        result.extend(chunk)
    return bytes(result)


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        if isinstance(self.request, tuple):
            data, channel = self.request
            self.server.counts["udp"] += 1
            channel.sendto(data, self.client_address)
        else:
            self.server.counts["tcp"] += 1
            self.request.settimeout(TIMEOUT)
            while data := self.request.recv(8192):
                self.server.counts["tcp_bytes"] += len(data)
                self.request.sendall(data)


class Proxy(socketserver.BaseRequestHandler):
    def handle(self):
        self.server.counts["control"] += 1
        client = self.request
        client.settimeout(TIMEOUT)
        try:
            version, length = read(client, 2)
            if version != 5 or not length or 0 not in read(client, length):
                client.sendall(b"\x05\xff")
                return
            client.sendall(b"\x05\x00")
            version, command, reserved, kind = read(client, 4)
            if (version, reserved, kind) != (5, 0, 1):
                self.reject()
                return
            address = b"\x01" + read(client, 6)
            if command == 1 and address in self.server.targets:
                self.tcp(client)
            elif command == 3 and address == EMPTY:
                self.udp(client)
            else:
                self.reject()
        except (EOFError, ConnectionError, TimeoutError):
            return

    def reject(self):
        self.server.counts["denied"] += 1
        self.request.sendall(b"\x05\x02\x00" + EMPTY)

    def tcp(self, client):
        with socket.create_connection(self.server.tcp, TIMEOUT) as upstream:
            client.sendall(b"\x05\x00\x00" + EMPTY)
            while True:
                ready, _, _ = select([client, upstream], [], [], TIMEOUT)
                if not ready:
                    return
                for source in ready:
                    data = source.recv(8192)
                    if not data:
                        return
                    (upstream if source is client else client).sendall(data)

    def udp(self, client):
        with socket.socket(type=socket.SOCK_DGRAM) as relay, socket.socket(type=socket.SOCK_DGRAM) as upstream:
            relay.bind((LOCAL, 0))
            upstream.connect(self.server.udp)
            upstream.settimeout(TIMEOUT)
            client.sendall(b"\x05\x00\x00\x01" + socket.inet_aton(LOCAL) + struct.pack("!H", relay.getsockname()[1]))
            peer = None
            while True:
                ready, _, _ = select([client, relay], [], [], TIMEOUT)
                if not ready or client in ready:
                    return
                packet, sender = relay.recvfrom(65535)
                if sender[0] != LOCAL or (peer is not None and sender != peer) or packet[:10] not in self.server.headers:
                    self.server.counts["dropped"] += 1
                    continue
                peer = sender
                upstream.send(packet[10:])
                relay.sendto(packet[:10] + upstream.recv(65535), sender)


@contextmanager
def fixture(dual=False):
    counts = Counter()
    with ExitStack() as stack:
        def start(server, handler):
            service = stack.enter_context(server((LOCAL, 0), handler))
            service.counts = counts
            service.targets = (TARGET, SECOND) if dual else (TARGET,)
            service.headers = tuple(bytes(3) + target for target in service.targets)
            worker = Thread(target=service.serve_forever, args=(0.02,))
            worker.start()
            stack.callback(worker.join)
            stack.callback(service.shutdown)
            return service

        tcp = start(socketserver.TCPServer, Echo)
        udp = start(socketserver.UDPServer, Echo)
        proxy = start(socketserver.ThreadingTCPServer if dual else socketserver.TCPServer, Proxy)
        proxy.tcp, proxy.udp = tcp.server_address, udp.server_address
        yield proxy.server_address, counts


class Loopback(unittest.TestCase):
    def connect(self, address, command, target):
        client = socket.create_connection(address, TIMEOUT)
        self.addCleanup(client.close)
        client.sendall(b"\x05\x01\x00")
        self.assertEqual(read(client, 2), b"\x05\x00")
        client.sendall(bytes((5, command, 0)) + target)
        return client, read(client, 10)

    def test_second_host_requires_dual(self):
        for dual in (False, True):
            with fixture(dual) as (address, _):
                client, reply = self.connect(address, 1, SECOND)
                with client:
                    self.assertEqual(reply[1], 0 if dual else 2)

    def test_tcp(self):
        with fixture() as (address, counts):
            for target in (TARGET[:-1] + b"\x00", b"\x01" + socket.inet_aton(LOCAL) + TARGET[-2:]):
                client, reply = self.connect(address, 1, target)
                self.assertEqual(reply[1], 2)
                client.close()
            self.assertEqual(counts, {"denied": 2, "control": 2})
            client, reply = self.connect(address, 1, TARGET)
            with client:
                self.assertEqual(reply[1], 0)
                payload = secrets.token_bytes(16384)
                client.sendall(payload)
                self.assertEqual(read(client, len(payload)), payload)
            self.assertEqual(counts, {"denied": 2, "tcp": 1, "control": 3, "tcp_bytes": len(payload)})

    def test_udp(self):
        with fixture() as (address, counts):
            client, reply = self.connect(address, 3, EMPTY)
            with client, socket.socket(type=socket.SOCK_DGRAM) as udp:
                self.assertEqual(reply[:8], b"\x05\x00\x00\x01" + socket.inet_aton(LOCAL))
                udp.connect((LOCAL, int.from_bytes(reply[8:], "big")))
                udp.settimeout(TIMEOUT)
                for header in (bytes(3) + EMPTY, bytes(3) + TARGET[:-1] + b"\x00", b"\x00\x00\x01" + TARGET):
                    udp.send(header + b"reject")
                for size in (16, 1200):
                    packet = bytes(3) + TARGET + secrets.token_bytes(size)
                    udp.send(packet)
                    self.assertEqual(udp.recv(2048), packet)
                self.assertEqual(counts, {"dropped": 3, "udp": 2, "control": 1})


@dataclass(frozen=True)
class Route:
    interface: str
    session: str


# Model only. The ownership evidence is supplied by a synthetic journal.
def apply(table, journal, fail_after=None):
    if table.keys() & journal.keys():
        return "conflict"
    for index, (prefix, route) in enumerate(journal.items(), 1):
        table[prefix] = route
        if index == fail_after:
            return "partial"
    return "active"


def recover(table, journal):
    conflicts = []
    for prefix, expected in reversed(list(journal.items())):
        if prefix not in table:
            continue
        if table[prefix] != expected:
            conflicts.append(prefix)
        else:
            del table[prefix]
    return conflicts


def snapshot(table):
    return {prefix: [entry.interface, entry.session] for prefix, entry in table.items()}


def recover_offline():
    record = json.load(sys.stdin)
    table, journal = (
        {prefix: Route(*entry) for prefix, entry in record[key].items()}
        for key in ("table", "journal")
    )
    conflicts = recover(table, journal)
    json.dump({"table": snapshot(table), "conflicts": conflicts}, sys.stdout)
    return 2 if conflicts else 0


class Recovery(unittest.TestCase):
    def setUp(self):
        self.base = {"default": Route("physical", "external")}
        self.table = self.base.copy()
        self.target = "192.0.2.12/32"
        self.journal = dict.fromkeys(("attached", self.target), Route("virtual", "first"))

    def test_independent_recovery(self):
        self.assertEqual(apply(self.table, self.journal), "active")
        for conflict in (False, True):
            expected = self.base.copy()
            if conflict:
                expected[self.target] = self.table[self.target] = Route("virtual", "second")
            record = dict(table=snapshot(self.table), journal=snapshot(self.journal))
            result = subprocess.run(
                [sys.executable, "-I", "-B", __file__, "recover-offline"],
                text=True, input=json.dumps(record), capture_output=True, timeout=TIMEOUT
            )
            self.assertEqual(result.returncode, 2 if conflict else 0)
            self.assertEqual(json.loads(result.stdout), {
                "table": snapshot(expected), "conflicts": [self.target] if conflict else []
            })

    def test_conflict(self):
        self.table[self.target] = Route("existing", "external")
        before = self.table.copy()
        self.assertEqual(apply(self.table, self.journal), "conflict")
        self.assertEqual(self.table, before)

    def test_partial_and_repeated_recovery(self):
        for step in (1, 2, None):
            self.assertEqual(apply(self.table, self.journal, step), "partial" if step else "active")
            self.assertEqual(len(self.table), 1 + (step or 2))
            for _ in range(2):
                self.assertEqual(recover(self.table, self.journal), [])
                self.assertEqual(self.table, self.base)

    def test_foreign_change_and_reused_interface(self):
        for new in (Route("other", "external"), Route("virtual", "second")):
            table = self.base.copy()
            self.assertEqual(apply(table, self.journal), "active")
            table[self.target] = new
            self.assertEqual(recover(table, self.journal), [self.target])
            self.assertEqual(table, {**self.base, self.target: new})


if __name__ == "__main__":
    if os.geteuid() == 0:
        sys.exit("Run as an ordinary user")
    if sys.argv[1:] == ["recover-offline"]:
        sys.exit(recover_offline())
    unittest.main(verbosity=2)
