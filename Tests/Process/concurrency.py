"""Exercise production DNS pipes and controller queues without system network capture."""
import hashlib
import json
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
from contextlib import ExitStack

work = Path(sys.argv[1])
core = Path(sys.argv[2]).resolve()
command = [work / "test", "--concurrency"]
report = dict(Code=204, Milliseconds=1, Exit="DIRECT", Rule="", Payload="", Failure="")


def accept(listener, stack):
    peer, _ = listener.accept()
    peer.settimeout(4)
    return stack.enter_context(peer)


def request(peer):
    with peer.makefile("rb") as reader:
        path = reader.readline().split()[1]
        headers = {}
        while (line := reader.readline()) != b"\r\n":
            key, value = line.split(b":", 1)
            headers[key.lower()] = value.strip()
        reader.read(int(headers[b"content-length"]))
        return path


def reply(peer, data):
    body = json.dumps(data).encode()
    peer.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: " +
                 str(len(body)).encode() + b"\r\n\r\n" + body)


with socket.socket(socket.AF_UNIX) as listener:
    path = str(work / "checks.sock")
    listener.bind(path)
    listener.listen(128)
    listener.settimeout(5)
    with subprocess.Popen(command + ["services", path, str(os.getpid())], stdin=subprocess.PIPE) as child, ExitStack() as stack:
        peers = [accept(listener, stack) for _ in range(128)]
        paths = [request(peer) for peer in peers]
        assert paths.count(b"/wayline/compare") == paths.count(b"/wayline/check") == 64
        child.stdin.write(b"ready\n")
        child.stdin.flush()
        stats = accept(listener, stack)
        assert request(stats) == b"/wayline/tun/dns/session"
        reply(stats, dict(OK=True, Cursor=0, Revision=1, Recording=False, Port=0, Count=0, Hits=0, Size=0))
        probe = accept(listener, stack)
        assert request(probe) == b"/wayline/probe"
        reply(probe, report)
        for peer in peers:
            reply(peer, report)
        assert child.wait(timeout=10) == 0
    print("PASS 256 initial descriptors, 128 held requests, independent DNS control and chain probe", flush=True)

resources = work / "Contents/Resources"
resources.mkdir(parents=True, exist_ok=True)
with core.open("rb") as binary:
    (resources / "Core.sha256").write_bytes(hashlib.sha256(binary.read()).digest())


def question(peer):
    length = int.from_bytes(peer.recv(2, socket.MSG_WAITALL), "big")
    query = peer.recv(length, socket.MSG_WAITALL)
    end = query.index(b"\x00", 12) + 5
    reply = (query[:2] + bytes.fromhex("8180 0001 0001 0000 0000") +
             query[12:end] + bytes.fromhex("c00c 0001 0001 0000001e 0004 c000020c"))
    return len(reply).to_bytes(2, "big") + reply


def workers(child):
    rows = subprocess.check_output(["ps", "-axo", "ppid=,pid=,rss="]).splitlines()
    return [(int(pid), int(rss)) for parent, pid, rss in (row.split() for row in rows)
            if int(parent) == child.pid]


def standalone(mode):
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket())
        listener.bind(("127.0.0.1", 0))
        listener.listen(64)
        listener.settimeout(8)
        child = stack.enter_context(subprocess.Popen(command + [mode, core, str(listener.getsockname()[1])],
                                                    stdin=subprocess.PIPE))
        # Hold all questions open. Even the largest batch must use just one child.
        count = 2 if mode in ("dns-order", "dns-partial-crash") else 64
        peers = [accept(listener, stack) for _ in range(count)]
        replies = [question(peer) for peer in peers]
        (pid, rss), = workers(child)
        if mode == "dns-cancel":
            child.stdin.write(b"cancel\n")
            child.stdin.flush()
        elif mode in ("dns-crash", "dns-partial-crash"):
            if mode == "dns-partial-crash":
                # Receiving the replacement proves the first success was delivered.
                # Two queries are now in flight and the fourth is still queued.
                peers[0].sendall(replies[0])
                question(accept(listener, stack))
            os.kill(pid, signal.SIGKILL)
        elif mode == "dns-order":
            # The missing route finishes ahead of the first held query. Only
            # one replacement may start until we release another slot.
            assert not select.select([listener], [], [], 0.2)[0]
            peers[1].sendall(replies[1])
            last = accept(listener, stack)
            last.sendall(question(last))
            # Keep the last outstanding query unanswered until its own five-second deadline.
        else:
            for peer, data in reversed(list(zip(peers, replies))):
                peer.sendall(data)
        assert child.wait(timeout=8 if mode == "dns-order" else 4) == 0
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("DNS child still running")
        print(f"PASS {mode}: {count} held questions, one worker ({rss} KiB RSS), reaped", flush=True)


for mode in ("dns", "dns-order", "dns-cancel", "dns-crash", "dns-partial-crash"):
    standalone(mode)
