"""Loopback-only target, two SOCKS servers and a deterministic rejecting peer."""
import select
import socket
import time
import struct
import threading
from contextlib import ExitStack

HOST = '127.0.0.1'
DOMAIN = 'app.invalid'


def bind(kind=socket.SOCK_STREAM, port=0):
    sock = socket.socket(socket.AF_INET, kind)
    sock.bind((HOST, port))
    return sock


def port(sock):
    return sock.getsockname()[1]


def address(host, number):
    prefix = b'\1' + socket.inet_aton(HOST) if host == HOST else bytes([3, len(host)]) + host.encode()
    return prefix + struct.pack('!H', number)


def connect(number):
    return socket.create_connection((HOST, number), timeout=4)


def read(sock, size):
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError
        data.extend(chunk)
    return bytes(data)


def destination(sock):
    kind = read(sock, 1)[0]
    if kind == 1:
        host = socket.inet_ntoa(read(sock, 4))
    elif kind == 3:
        host = read(sock, read(sock, 1)[0]).decode()
    elif kind == 4:
        host = socket.inet_ntop(socket.AF_INET6, read(sock, 16))
    else:
        raise ValueError('unexpected SOCKS address')
    return host, int.from_bytes(read(sock, 2), 'big')


def spawn(fn, *args):
    threading.Thread(target=fn, args=args, daemon=True).start()


class Lab(ExitStack):
    def __init__(self):
        super().__init__()
        self.receipts = {}
        self.attempts = []
        self.feed = None
        self.https_hellos = []
        self.paths = {}
        self.relays = {}
        self.registry = threading.Lock()
        self.held = threading.Event()
        self.release = threading.Event()

    def __enter__(self):
        super().__enter__()
        try:
            self.dns = self.listener('dns')
            self.smart = self.listener('smart')
            self.dns_paths = []
            self.dns_ports = []
            self.dns_held = threading.Event()
            self.dns_release = threading.Event()
            self.target = self.listener('target')
            self.b = self.listener('B')
            self.a = self.listener('A')
            self.dead = self.listener('dead')
            # A SOCKS server can reject UDP ASSOCIATE after advertising an address.
            # Keep that loopback UDP port reserved as well.
            self.enter_context(bind(socket.SOCK_DGRAM, self.dead))
            self.other = self.listener('other')
            for p in (self.target, self.other):
                spawn(self.datagrams, self.enter_context(bind(socket.SOCK_DGRAM, p)))
            return self
        except Exception:
            self.close()
            raise

    def listener(self, name):
        server = self.enter_context(bind())
        server.listen()
        spawn(self.accept, server, name)
        return port(server)

    def accept(self, server, name):
        while True:
            try:
                sock, peer = server.accept()
            except OSError:
                return
            spawn(self.serve, sock, peer, name)

    def datagrams(self, sock):
        while True:
            try:
                data, peer = sock.recvfrom(4096)
                with self.registry:
                    self.receipts[data] = self.paths.get(('udp', peer[1]), '')
                if data.startswith(b"hold:"):
                    self.held.set()
                    assert self.release.wait(4)
                sock.sendto(data, peer)
            except OSError:
                return

    def serve(self, client, peer, name):
        with client:
            try:
                client.settimeout(12)
                with self.registry:
                    path = self.paths.get(('tcp', peer[1]), '')
                if name in ('dns', 'smart'):
                    query = read(client, int.from_bytes(read(client, 2), 'big'))
                    # Echo just the single uncompressed question, stripping OPT.
                    end = query.index(0, 12) + 5
                    self.dns_ports.append(port(client))
                    self.dns_paths.append(path)
                    if query[12:].startswith(b'\x07pending') and (name, path) in (('dns', 'A'), ('smart', '')):
                        self.dns_held.set()
                        if not self.dns_release.wait(5):
                            return
                    answer = bytes([192, 0, 2, {'': 10, 'A': 11, 'B': 12}[path]])
                    if name == 'smart':
                        answer = socket.inet_aton(HOST)
                    data = query[:2] + struct.pack('!5H', 0x8180, 1, 1, 0, 0) + query[12:end]
                    data += struct.pack('!3HIH', 0xc00c, 1, 1, 30, 4) + answer
                    client.sendall(struct.pack('!H', len(data)) + data)
                    return
                if name in ('target', 'other'):
                    while True:
                        data = read(client, 16)
                        if data.startswith((b'GET ', b'HEAD ')):
                            time.sleep(.012)
                            client.sendall(b'HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n')
                            return
                        self.receipts[data] = path
                        client.sendall(data)
                read(client, read(client, 2)[1])
                client.sendall(b'\5\0')
                command = read(client, 3)[1]
                host, number = destination(client)
                self.attempts.append((name, command, host, number))
                if command == 1 and number == 443 and host in ('203.0.113.20', '2001:db8::12'):
                    # No outbound connection. Observe the original SNI then interrupt TLS.
                    client.sendall(b'\5\0\0' + address(HOST, port(client)))
                    header = read(client, 5)
                    hello = read(client, int.from_bytes(header[3:], 'big'))
                    if header[0] == 22 and b'verify.example.org' in hello:
                        self.https_hellos.append((name, host))
                    return
                if name == 'dead':
                    client.sendall(b'\5\5\0' + address(HOST, port(client)))
                    return
                path += name
                if command == 3:
                    self.relay_udp(client, name)
                    return
                # Only A may reach B. Never resolve or dial a client-supplied host.
                if command != 1 or host not in (HOST, DOMAIN, 'example.org', 'other.example.org',
                                                 'route.example.org', 'cold.example.org', 'pending.example.org'):
                    return
                if number not in (self.target, self.other, self.dns, self.smart, self.feed) and not (name == 'A' and number in (self.b, self.dead)):
                    return
                with bind() as upstream:
                    key = ('tcp', port(upstream))
                    self.paths[key] = path
                    try:
                        upstream.settimeout(10)
                        upstream.connect((HOST, number))
                        client.sendall(b'\5\0\0' + address(HOST, port(upstream)))
                        while True:
                            ready = select.select([client, upstream], [], [], 10)[0]
                            if not ready:
                                return
                            for side in ready:
                                data = side.recv(4096)
                                if not data:
                                    return
                                (client if side is upstream else upstream).sendall(data)
                    finally:
                        self.paths.pop(key, None)
            except (OSError, EOFError):
                pass

    def relay_udp(self, control, path):
        with bind(socket.SOCK_DGRAM) as inbound, bind(socket.SOCK_DGRAM) as upstream:
            key = ('udp', port(upstream))
            self.relays[port(inbound)] = path
            try:
                inbound.settimeout(4)
                upstream.settimeout(4)
                control.sendall(b'\5\0\0' + address(HOST, port(inbound)))
                while True:
                    data, peer = inbound.recvfrom(4096)
                    if len(data) < 10 or data[:8] != bytes(3) + b'\1' + socket.inet_aton(HOST):
                        return
                    number = int.from_bytes(data[8:10], 'big')
                    # Derive the route from datagram senders, never from ASSOCIATE.
                    self.paths[key] = self.paths.get(('udp', peer[1]), '') + path
                    via_b = path == 'A' and self.relays.get(number) == 'B'
                    if number not in (self.target, self.other, self.dns) and not via_b:
                        return
                    upstream.sendto(data[10:], (HOST, number))
                    inbound.sendto(data[:10] + upstream.recv(4096), peer)
            finally:
                self.paths.pop(key, None)
                self.relays.pop(port(inbound), None)
