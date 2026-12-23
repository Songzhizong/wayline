"""Loopback port allocator and controller replacement for identity/cancellation checks."""
import http.server
import os
import socket
import socketserver
import subprocess
import sys
import threading
import time


class Target(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        line = self.rfile.readline(512)
        if line.startswith(b"HEAD /delay "):
            self.server.heads += 1
            time.sleep(0.01)
            self.wfile.write(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        elif line.startswith(b"HEAD /slow "):
            self.server.slow.set()
            time.sleep(2)
        elif line == b"wayline-test\n":
            self.server.echoes += 1
            self.wfile.write(b"direct-ok\n")
            self.rfile.read(1)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        assert self.path == "/version"
        if self.server.requests:
            time.sleep(4)
            return
        self.server.requests += 1
        self.send_response(200)
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self.wfile.write(b'11\r\n{"version":"uds"}\r\n0\r\n\r\n')


class Fixture(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True
    requests = 0


work, core = sys.argv[1:]
with Fixture(work + "/mock.sock", Handler) as server, socketserver.ThreadingTCPServer(("127.0.0.1", 0), Target) as target:
    with socket.socket() as tcp:
        tcp.bind(("127.0.0.1", 0))
        port = tcp.getsockname()[1]
    target.slow = threading.Event()
    target.heads = target.echoes = 0
    threading.Thread(target=target.serve_forever, daemon=True).start()
    server.timeout = 0.1
    with subprocess.Popen([work + "/test", work, core, str(port), str(os.getpid()), str(target.server_address[1])]) as test:
        deadline = time.monotonic() + 90
        while test.poll() is None:
            if time.monotonic() >= deadline:
                test.kill()
                raise TimeoutError("Swift process tests stalled")
            server.handle_request()
        target.shutdown()
        if test.returncode == 0:
            assert target.slow.is_set() and target.heads == 1 and target.echoes == 1
        sys.exit(test.returncode)
