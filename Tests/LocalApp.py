"""Signed isolated UI harness. A real client and target verify a live rule edit."""
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Barrier, Lock, Thread
import secrets
import select
import socket
import subprocess
import sys

host = '127.0.0.1'
with socket.socket() as reservation, socket.socket(type=socket.SOCK_DGRAM) as udp:
    reservation.bind((host, 0))
    address = reservation.getsockname()
    udp.bind(address)
    with socket.socket() as extra, socket.socket(type=socket.SOCK_DGRAM) as extra_udp:
        extra.bind((host, 0))
        extra_udp.bind(extra.getsockname())
        second = extra.getsockname()[1]

# Separate signed app processes, same endpoint. Only this parent owns the blocker.
check = [sys.argv[1], '--local-runtime', '--check-bind', str(address[1])]
for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
    with socket.socket(type=kind) as blocker:
        blocker.bind(address)
        if kind == socket.SOCK_STREAM:
            blocker.listen()
        subprocess.run(check + ['--occupied'], timeout=45, check=True)
subprocess.run(check, timeout=45, check=True)
subprocess.run(check + ['--share-lan'], timeout=45, check=True)
print('PASS signed AppSession: external TCP and UDP conflicts, immediate relaunch on same port')

def marker(name):
    assert select.select([app.stdout], [], [], 45)[0]
    line = app.stdout.readline()
    assert line.strip() == name, (line, app.poll())

def client():
    s = socket.create_connection(address, 4)
    s.sendall(f'CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n'.encode() + token)
    return s

# Keep each wave open until its expected peers arrive on the real loopback listener.
waves = {limit: Barrier(limit, timeout=3) for limit in (2, 6)}
active = {limit: 0 for limit in waves}
peaks = active.copy()
lock = Lock()

class Website(BaseHTTPRequestHandler):
    def do_CONNECT(self):
        # A synthetic proxy pair on one socket. Never opens outbound connections.
        if self.path == "127.0.0.1:34567":
            self.connection.settimeout(5)
            self.wfile.write(b"HTTP/1.1 200 OK\r\n\r\n")
            self.handle_one_request()
            return
        if self.path != "127.0.0.1:23456":
            return self.send_error(400)
        self.connection.settimeout(5)
        self.wfile.write(b"HTTP/1.1 200 OK\r\n\r\n")
        for expected in (b"CONNECT 127.0.0.1:34567 ", b"HEAD /chain-test "):
            if not self.rfile.readline(4096).startswith(expected):
                return
            while True:
                line = self.rfile.readline(4096)
                if not line:
                    return
                if line == b"\r\n":
                    break
            self.wfile.write(b"HTTP/1.1 200 OK\r\n\r\n")

    def do_HEAD(self):
        if self.path.startswith("/checks/"):
            limit = int(self.path.split("/")[2])
            with lock:
                active[limit] += 1
                peaks[limit] = max(peaks[limit], active[limit])
            try:
                waves[limit].wait()
            finally:
                with lock:
                    active[limit] -= 1
        self.send_response(204)
        self.end_headers()

    do_GET = do_HEAD

    def log_message(self, *args):
        pass

with ThreadingHTTPServer((host, 0), Website) as website, socket.socket() as target:
    Thread(target=website.serve_forever, daemon=True).start()
    target.bind((host, 0))
    target.listen()
    target.settimeout(5)
    port = target.getsockname()[1]
    token = secrets.token_bytes(24)
    app = subprocess.Popen([sys.argv[1], '--local-runtime', str(website.server_port), str(second), str(address[1])], stdout=subprocess.PIPE)
    try:
        marker(b'LISTENING')
        assert peaks == {2: 2, 6: 6}, peaks
        print('PASS overview service concurrency', peaks)
        with client() as old, target.accept()[0] as incoming:
            incoming.settimeout(5)
            assert incoming.recv(len(token), socket.MSG_WAITALL) == token
            marker(b'RELOADED')
            old.sendall(token)
            assert incoming.recv(len(token), socket.MSG_WAITALL) == token
            with client():
                assert not select.select([target], [], [], 1)[0], 'new request bypassed REJECT'
        status = app.wait(timeout=40)
        result = app.stdout.read().decode().strip()
        assert status == 0 and "PASS signed AppSession" in result, (status, result)
        print(result)
    finally:
        if app.poll() is None:
            app.terminate()
            app.wait(timeout=10)
    for language in ('en', 'zh-Hans'):
        subprocess.run([sys.argv[1], '--rule-diagnostic', str(address[1]), language,
                        '-AppleLanguages', f'({language})'], timeout=60, check=True)
    subprocess.run([sys.argv[1], '--configuration-burst', str(address[1]), str(website.server_port)],
                   timeout=120, check=True)

subprocess.run([sys.argv[1], '--local-runtime', '--service-candidate', str(address[1])], timeout=60, check=True)

# Pair menu and disk checks in the signed app with an independent TCP receiver.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'Runtime'))
import run

with run.Lab() as run.lab:
    run.mixed, run.target = address[1], run.lab.target
    for language in ('en', 'zh-Hans'):
        command = [sys.argv[1], '--local-runtime',
                   '--choice-recovery', str(run.mixed), str(run.lab.a), str(run.lab.b), language,
                   '-PreviewProxyProviders', '-AppleLanguages', f'({language})']
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as app:
            try:
                for expected in 'ABAAABAA':
                    marker(expected.encode())
                    run.probe(expected)
                    app.stdin.write(b'ok\n')
                    app.stdin.flush()
                assert app.wait(timeout=35) == 0
                print(app.stdout.read().decode().strip(), 'ABAAABAA')
            finally:
                if app.poll() is None:
                    app.terminate()
