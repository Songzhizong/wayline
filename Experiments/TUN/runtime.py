"""Explicit 1D acceptance using only the development app and its signed Helper."""
import ctypes
import os
import re
import signal
from pathlib import Path
import select
import socket
import socketserver
import struct
from collections import Counter
from contextlib import ExitStack, contextmanager
from threading import Thread
import subprocess
import sys
import tempfile
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import dual as batch_probe
from verify import Echo, LOCAL, read
from live import SUDO, exchange, fixture, run, scoped_exit_matches, snapshot

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / ".build/Wayline.app"
STATE = "/private/var/run/local.wayline.tun"
PENDING = ROOT / ".build/tun-runtime-pending"
STALLS = ("stall-revoke", "stall-timeout", "stall-restart")
ACTIVE_FAULTS = ("link-loss", "switch", "loop")
NETWORK_FAULTS = (*ACTIVE_FAULTS, "gateway", "dns-address")
RECOVERY_TIMEOUT = 23  # Helper waits up to 20s, including scoped route expiry.


def check_egress(baseline, interface, tests):
    # Compare the scoped kernel lookup against the original actual gateway,
    # without exposing network data or sending traffic to it.
    device = next(line.split()[1] for line in baseline[0] if line.startswith(b"interface:"))
    report = run("/sbin/route", "-n", "get", "-ifscope", device, "192.0.2.12")
    if not scoped_exit_matches(baseline[0], report.splitlines()):
        raise RuntimeError("scoped egress mismatch")
    output = run(tests, "-test.v", "-test.run", "^TestDNS(ProtocolsPlain|ProtocolResolverRoles)$",
                 timeout=8)
    for name in (b"TestDNSProtocolsPlain", b"TestDNSProtocolResolverRoles"):
        if b"--- PASS: " + name + b" " not in output:
            raise RuntimeError("missing resolver evidence")
    if snapshot(interface)[1] != baseline[1]:
        raise RuntimeError("control path changed during DNS test")
    print("PASS scoped route, loopback DIRECT, DNS roles and UDP to TCP fallback", flush=True)


class NodeResolver(socketserver.BaseRequestHandler):
    def handle(self):
        udp = isinstance(self.request, tuple)
        if udp:
            query, channel = self.request
        else:
            self.request.settimeout(3)
            query = read(self.request, int.from_bytes(read(self.request, 2), "big"))
        question = b"\x04node\x07example\x03org\0\0\x01\0\x01"
        if query[12:12 + len(question)].lower() != question:
            self.server.counts["unexpected"] += 1
            return
        self.server.counts["udp" if udp else "tcp_dns"] += 1
        # Require a TCP retry to obtain the only usable address.
        reply = query[:2] + struct.pack("!5H", 0x8380 if udp else 0x8180, 1, int(not udp), 0, 0)
        reply += query[12:12 + len(question)]
        if udp:
            channel.sendto(reply, self.client_address)
        else:
            reply += b"\xc0\x0c" + struct.pack("!HHIH4s", 1, 1, 30, 4, socket.inet_aton(self.server.answer))
            self.request.sendall(struct.pack("!H", len(reply)) + reply)


@contextmanager
def endpoints(answer):
    counts = Counter()
    with ExitStack() as stack:
        def start(server, handler, port=0):
            service = stack.enter_context(server((LOCAL, port), handler))
            service.counts = counts
            service.answer = answer
            worker = Thread(target=service.serve_forever, args=(0.02,))
            worker.start()
            stack.callback(worker.join)
            stack.callback(service.shutdown)
            return service.server_address[1]

        dns = start(socketserver.TCPServer, NodeResolver)
        start(socketserver.UDPServer, NodeResolver, dns)
        yield dns, start(socketserver.TCPServer, Echo), counts


def direct_tcp(port, direct):
    payload = os.urandom(16384)
    with socket.create_connection((LOCAL, port), 3) as client:
        client.sendall(b"\x05\x01\x00")
        if read(client, 2) != b"\x05\x00":
            raise RuntimeError("mixed handshake failed")
        client.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(LOCAL) + struct.pack("!H", direct))
        if read(client, 3) != b"\x05\x00\x00":
            raise RuntimeError("DIRECT failed")
        kind = read(client, 1)[0]
        size = read(client, 1)[0] if kind == 3 else {1: 4, 4: 16}[kind]
        read(client, size + 2)
        client.sendall(payload)
        if read(client, len(payload)) != payload:
            raise RuntimeError("DIRECT payload mismatch")


def tcp_evidence(data, original, tunnel):
    if original <= 0 or original == tunnel:
        return False
    return data == f"7443 0\n7443 {original}\n1080 {original}\n1080 {original}\n".encode()


def node_evidence(data, prefix, proxy, original):
    # A blocked connect may trigger native retries. Every attempt must match.
    if not data.startswith(prefix) or proxy in (7443, 1080):
        return False
    rows = data[len(prefix):].splitlines(keepends=True)
    return bool(rows) and all(row == f"{proxy} {original}\n".encode() for row in rows)


def dial_selected_node(index):
    # Bind the test client to this utun, independently of the core under test.
    with socket.socket() as client:
        client.settimeout(3)
        client.setsockopt(socket.IPPROTO_IP, 25, index)
        if client.getsockopt(socket.IPPROTO_IP, 25) != index:
            raise RuntimeError("test client binding failed")
        client.bind(("198.18.0.1", 0))
        try:
            client.connect(("192.0.2.12", 7443))
            client.sendall(os.urandom(32))
            if client.recv(1):
                raise RuntimeError("unexpected payload from blocked node")
        except (ConnectionError, socket.timeout):
            pass  # Neither silence nor a reset is evidence. Require the socket record.


class AuditToken(ctypes.Structure):
    _fields_ = [("opaque", ctypes.c_uint32 * 8)]

    def send(self, sig):
        return ctypes.CDLL("/usr/lib/libSystem.B.dylib").proc_signal_with_audittoken(
            ctypes.byref(self), sig) == 0


def session_holder(grant, children):
    raw = run(*SUDO, "/usr/bin/xattr", "-px", "local.wayline.tun.holder.v1", STATE + "/session")
    data = bytes.fromhex(raw.decode())
    if len(data) != 16 + ctypes.sizeof(AuditToken) or data[:16] != uuid.UUID(grant).bytes:
        raise RuntimeError("wrong holder session")
    token = AuditToken.from_buffer_copy(data, 16)
    pid = ctypes.CDLL("/usr/lib/libbsm.dylib").audit_token_to_pid(token)
    if str(pid).encode() not in children or b" run-single-target-v2" not in run(
            "/bin/ps", "-ww", "-p", str(pid), "-o", "command="):
        raise RuntimeError("unexpected lease holder")
    return token, pid


def scratch_files(pid):
    # SIGKILL of both owners bypasses their normal user-space cleanup.
    # Track only paths opened by this test core, including inode identity.
    files = run("/usr/sbin/lsof", "-nP", "-p", str(pid), "-Fn").decode().splitlines()
    paths = {}
    for line in files:
        match = re.fullmatch(r"n(/(?:private/)?tmp/wld?-[0-9A-F-]{36})/(WaylineCore|egress)", line)
        if not match:
            continue
        directory = Path(match[1])
        if directory.lstat().st_uid != os.getuid() or directory.is_symlink():
            raise RuntimeError("unexpected test workspace")
        paths[directory] = directory.lstat()
        for child in directory.iterdir():
            if child.name in ("WaylineCore", "core.sock", "cache.db", "dial", "dns-version", "egress"):
                paths[child] = child.lstat()
    return paths


def cleanup_scratch(paths):
    for path, original in reversed(list(paths.items())):
        try:
            if os.path.samestat(original, path.lstat()):
                if path.is_dir() and not path.is_symlink():
                    path.rmdir()
                else:
                    path.unlink()
        except FileNotFoundError:
            pass


def stall(mode, grant, children, bundle, helper, owner, app, recovery, interface):
    if mode == "stall-timeout":
        time.sleep(3.5)  # The live receiver must survive a full watchdog interval.
    token, pid = session_holder(grant, children)
    restarting = mode == "stall-restart"
    marker = bundle.parent / "closing"
    with ExitStack() as stack:
        if restarting:
            scratch = scratch_files(pid)
            stack.callback(marker.unlink, missing_ok=True)
            # Exact staged path, grant, user and parent. No installed service matches.
            pattern = re.escape(f"{helper} --single-target {grant} {os.getuid()} {app.pid}").replace(r"\ ", " ")
            run(*SUDO, "/usr/bin/pkill", "-KILL", "-x", "-f", pattern)
            if owner.wait(3) not in (-signal.SIGKILL, 128 + signal.SIGKILL):
                raise RuntimeError("unexpected helper exit")
            app.kill()
            app.wait(3)
            deadline = time.monotonic() + 2
            while not marker.exists():
                if time.monotonic() >= deadline:
                    raise RuntimeError("missing teardown stall")
                time.sleep(0.02)
        else:
            if not token.send(signal.SIGSTOP):
                raise RuntimeError("cannot pause test core")
            stack.callback(token.send, signal.SIGCONT)
            time.sleep(0.15)

        run(*recovery, str(uuid.uuid4()), expected=2)
        if restarting:
            if run("/bin/ps", "-p", str(pid), "-o", "ppid=").strip() != b"1":
                raise RuntimeError("expected orphaned core")
            snapshot(interface)
        elif not run("/bin/ps", "-p", str(pid), "-o", "state=").strip().startswith(b"T"):
            raise RuntimeError("test core not stopped")

        events = select.kqueue()
        stack.callback(events.close)
        watch = select.kevent(pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                              fflags=select.KQ_NOTE_EXIT)
        events.control([watch], 0)
        started = time.monotonic()
        tool = owner if mode == "stall-timeout" else stack.enter_context(subprocess.Popen([*recovery, grant]))
        result = events.control(None, 1, 8)
        exited = time.monotonic() - started
        if not result or not result[0].fflags & select.KQ_NOTE_EXIT or not 1.9 <= exited < 8:
            raise RuntimeError("stalled core exited outside recovery window")
        if tool.wait(RECOVERY_TIMEOUT):
            raise RuntimeError("holder recovery incomplete")
        if restarting:
            run(*recovery, grant)
            cleanup_scratch(scratch)
        return started, exited


def verify(helper, mode, tests=None, bundle=APP):
    dual = mode.startswith("dual-")
    interrupted = mode in batch_probe.FAULTS
    paused = interrupted or mode in ("dual-window", "dual-worker-loss")
    fault = mode in NETWORK_FAULTS
    evidence = bundle.parent / "tcp-proof"
    if fault:
        for suffix in ("", ".trigger", ".observed", ".blocked"):
            evidence.with_name(evidence.name + suffix).unlink(missing_ok=True)
    base = snapshot()
    if b"destination: default" not in base[0] or any(x.startswith(b"interface: utun") for x in base[0]):
        raise RuntimeError("target already routed")
    if dual:
        second = snapshot(second=True)
        if second[0] != base[0]:
            raise RuntimeError("second target already routed")
    before = set(socket.if_nameindex())
    grant = str(uuid.uuid4()).upper()
    answer = "192.0.2.12" if mode == "tcp-egress" else LOCAL
    with fixture(dual) as ((_, proxy), counts), endpoints(answer) as (dns, direct, paths), socket.socket() as reserve:
        reserve.bind(("127.0.0.1", 0))
        port = reserve.getsockname()[1]
        reserve.close()
        app = subprocess.Popen([bundle / "Contents/MacOS/Wayline", "-DualTargetTUN" if dual else "-SingleTargetTUN"],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        owner = None
        recovery = [*SUDO, helper, "--recover-tun"]
        try:
            if mode != "missing":
                PENDING.write_text(f"{helper}\n{grant}\n")
                parent = os.getpid() if mode == "wrong-parent" else app.pid
                command = "--dual-target" if dual and mode != "dual-mismatch" else "--single-target"
                writer = helper.parent / "writer" if paused else helper
                owner = subprocess.Popen([*SUDO, writer, command, grant, str(os.getuid()), str(parent)],
                                         stdin=subprocess.PIPE if paused else subprocess.DEVNULL,
                                         stdout=subprocess.PIPE if paused else None)
                deadline = time.monotonic() + 5
                endpoint = Path(STATE + "." + grant)
                while not endpoint.is_socket() or endpoint.stat().st_uid != os.getuid():
                    if owner.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError("helper unavailable")
                    time.sleep(0.02)
            app.stdin.write(f"{grant} {port} {proxy} {dns} {direct}\n".encode())
            app.stdin.flush()
            if interrupted:
                batch_probe.interrupt(mode, helper, grant, before, owner, app, counts, base, second, recovery, paths)
            else:
                if paused:
                    batch_probe.resume(owner, before, base, second, app, counts, paths)
                if not select.select([app.stdout], [], [], 20)[0]:
                    raise RuntimeError("app timeout")
                event = app.stdout.readline()
            if mode in ("missing", "wrong-parent", "dual-mismatch"):
                if event or app.wait(5) != 1 or counts or (owner and owner.wait(17) != 1):
                    raise RuntimeError("unauthorized startup")
            elif not interrupted:
                if event != b"routed-v3\n":
                    raise RuntimeError(f"runtime not verified, helper={owner.poll()}, app={app.wait(5)}")
                children = run("/usr/bin/pgrep", "-P", str(app.pid), "-x", "WaylineCore").splitlines()
                if len(children) != 2:
                    raise RuntimeError("expected independent core and DNS processes")
                during = set(socket.if_nameindex())
                added = during - before
                if len(added) != 1 or before - during:
                    raise RuntimeError("unexpected interface change")
                index, name = added.pop()
                if not name.startswith("utun") or snapshot(name)[1] != base[1]:
                    raise RuntimeError("unexpected control path change")
                if dual and snapshot(name, second=True)[1] != second[1]:
                    raise RuntimeError("second control path changed")
                run(*recovery, str(uuid.uuid4()), expected=2)
                if tests:
                    check_egress(base, name, tests)
                if mode == "tcp-egress" or fault:
                    device = next(line.split()[1] for line in base[0] if line.startswith(b"interface:"))
                    original = socket.if_nametoindex(device.decode())
                    proof = evidence.read_bytes()
                    if not tcp_evidence(proof, original, index):
                        raise RuntimeError("TCP socket evidence mismatch")
                    print("PASS unbound control, DIRECT TCP, SOCKS5 TCP and UDP control bindings", flush=True)
                direct_tcp(port, direct)
                if counts or paths != {"tcp": 1, "tcp_bytes": 16384}:
                    raise RuntimeError("DIRECT path mismatch")
                if mode == "tcp-egress":
                    dial_selected_node(index)
                    if counts or not node_evidence(evidence.read_bytes(), proof, proxy, original):
                        raise RuntimeError("selected node socket mismatch")
                else:
                    exchange(index, "LAB")
                if not paths["udp"] or not paths["tcp_dns"] or paths["unexpected"]:
                    raise RuntimeError("missing node bootstrap evidence")
                if mode != "tcp-egress" and counts != {"control": 2, "tcp": 1, "tcp_bytes": 16384, "udp": 2}:
                    raise RuntimeError("unexpected echo counters")
                if dual:
                    exchange(index, "LAB", second=True)
                    if counts != {"control": 4, "tcp": 2, "tcp_bytes": 32768, "udp": 4}:
                        raise RuntimeError("dual echo counters")
                if mode in ("dual-data-loss", "dual-worker-loss"):
                    started = time.monotonic()
                    if mode == "dual-data-loss":
                        (bundle.parent / "drop-health").touch()
                    else:
                        owner.stdin.write(b"K")
                        owner.stdin.flush()
                    if app.communicate(b"revoked\n", timeout=7)[0] or app.returncode:
                        raise RuntimeError("stale status after loss")
                    if mode == "dual-data-loss" and (bundle.parent / "drop-health.observed").read_bytes() != b"dropped":
                        raise RuntimeError("missing data loss evidence")
                    print(f"PASS {mode} app stopped {time.monotonic()-started:.2f}s", flush=True)
                elif fault:
                    started = time.monotonic()
                    evidence.with_suffix(".trigger").write_text(mode)
                    if app.communicate(b"revoked\n", timeout=5)[0] or app.returncode:
                        raise RuntimeError("network change left stale session")
                    stopped = time.monotonic()
                    if evidence.with_suffix(".observed").read_text() != mode or evidence.read_bytes() != proof:
                        raise RuntimeError("unobserved change or unexpected TCP connect")
                    if mode in ACTIVE_FAULTS and evidence.with_suffix(".blocked").read_text() != mode:
                        raise RuntimeError("missing post-loss dial refusals")
                elif mode in STALLS:
                    started, exited = stall(mode, grant, children, bundle, helper, owner, app, recovery, name)
                elif mode == "crash":
                    app.kill()
                    app.wait(5)
                elif mode == "dns-loss":
                    if app.communicate(b"drop-dns\n", timeout=6)[0] or app.returncode:
                        raise RuntimeError("DNS loss left an active runtime")
                elif mode in ("revoke", "dual-revoke"):
                    run(*recovery, grant, timeout=RECOVERY_TIMEOUT)
                else:
                    if app.communicate(b"stop\n", timeout=6)[0] or app.returncode:
                        raise RuntimeError("stop failed")
                code = owner.wait(RECOVERY_TIMEOUT)
                if mode in ("revoke", "dual-revoke", "stall-revoke", "stall-timeout"):
                    if app.communicate(b"revoked\n", timeout=6)[0] or app.returncode:
                        raise RuntimeError("stale runtime status")
                expected = 4 if mode == "dual-worker-loss" else 0
                if mode != "stall-restart" and code != expected and not (mode in ("revoke", "dual-revoke", "stall-revoke") and code == 3):
                    raise RuntimeError(f"automatic recovery failed ({code})")
                if mode == "tcp-egress":
                    if counts or not node_evidence(evidence.read_bytes(), proof, proxy, original):
                        raise RuntimeError("selected node retry mismatch")
                    print("PASS TUN to DNS-resolved SOCKS5 node socket binding", flush=True)
                for child in children:
                    try:
                        os.kill(int(child), 0)
                    except ProcessLookupError:
                        continue
                    raise RuntimeError("runtime child still present")
            if dual and snapshot(second=True) != second:
                raise RuntimeError("second target not restored")
            if snapshot() != base or set(socket.if_nameindex()) != before:
                raise RuntimeError("network state not restored")
            run(*SUDO, "/bin/test", "!", "-e", STATE + "/session")
            if mode in STALLS:
                print(f"PASS {mode} core exit {exited:.2f}s, baseline {time.monotonic()-started:.2f}s", flush=True)
            elif fault:
                print(f"PASS {mode} app stopped {stopped-started:.2f}s, baseline {time.monotonic()-started:.2f}s", flush=True)
            else:
                print("PASS signed runtime", mode, flush=True)
        finally:
            if app.poll() is None:
                app.kill()
                app.wait(5)
            if owner:
                owner.wait(RECOVERY_TIMEOUT)
                run(*recovery, grant, timeout=RECOVERY_TIMEOUT)


def main():
    if sys.argv[1:] not in (["--live-dual-target"], ["--live-single-target"], ["--live-egress"], ["--live-tcp-egress"], ["--live-network-change"], ["--live-stall"]) or not os.getuid() or PENDING.exists():
        raise SystemExit("explicit ordinary-user run with no pending recovery required")
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as tmp:
        tests = None
        if sys.argv[1] in ("--live-egress", "--live-tcp-egress"):
            tests = Path(tmp) / "dns.test"
            subprocess.run(["go", "test", "-mod=vendor", "-c", "-o", tests, "."],
                           cwd=ROOT / "WaylineCore", check=True,
                           env=dict(os.environ, GOWORK="off", GOPROXY="off"))
        if sys.argv[1] == "--live-dual-target":
            return acceptance(None, dual_work=Path(tmp))
        changes = sys.argv[1] == "--live-network-change"
        stall = sys.argv[1] == "--live-stall"
        acceptance(tests, Path(tmp) if changes or stall or sys.argv[1] == "--live-tcp-egress" else None, changes, stall)


def acceptance(tests, tcp_work=None, changes=False, stall=False, dual_work=None):
    leaf = run(sys.executable, "-I", ROOT / "Scripts/signing.py").decode().strip()
    run("/usr/bin/codesign", "--verify", "--strict", "--deep",
        f'-R=identifier "local.wayline.app.dev" and certificate leaf = H"{leaf}"', APP)
    bundle = APP
    if tcp_work:
        import tcp_probe
        bundle = (tcp_probe.build_stalled(APP, tcp_work, leaf) if stall
                  else tcp_probe.build(APP, tcp_work, leaf, changes))
        run("/usr/bin/codesign", "--verify", "--strict", "--deep",
            f'-R=identifier "local.wayline.app.dev" and certificate leaf = H"{leaf}"', bundle)
    binaries = [(APP / "Contents/Helpers/WaylineDevSvc", "WaylineDevSvc", "local.wayline.helper.dev")]
    if dual_work:
        binaries.extend(batch_probe.build(dual_work, leaf))
        import tcp_probe
        dropped = tcp_probe.build_stalled(APP, dual_work, leaf, data_loss=True)
        run("/usr/bin/codesign", "--verify", "--strict", "--deep",
            f'-R=identifier "local.wayline.app.dev" and certificate leaf = H"{leaf}"', dropped)
    with staged(binaries, leaf) as helper:
        modes = ("tcp-egress",) if tcp_work else ("missing", "wrong-parent", "stop", "dns-loss", "crash", "revoke")
        if dual_work:
            modes = ("dual-mismatch", "dual-data-loss", "dual-worker-loss", *batch_probe.FAULTS,
                     "dual-window", "dual-stop", "dual-revoke")
        elif changes:
            modes = NETWORK_FAULTS
        elif stall:
            modes = (*STALLS, "stop")
        for mode in modes:
            selected = APP if stall and mode != "stall-restart" else bundle
            if mode == "dual-data-loss":
                selected = dropped
            verify(helper, mode, tests if mode in ("stop", "tcp-egress") else None, selected)


@contextmanager
def staged(binaries, leaf):
    run(*SUDO, "/bin/mkdir", "-m", "700", STATE)
    stage = Path(run(*SUDO, "/usr/bin/mktemp", "-d", "/private/var/run/wayline.XXXXXXXX").decode().strip())
    helper = stage / "WaylineDevSvc"
    try:
        for source, name, identifier in binaries:
            dest = stage / name
            run(*SUDO, "/usr/bin/install", "-m", "755", "-o", "root", "-g", "wheel", source, dest)
            run(*SUDO, "/usr/bin/codesign", "--verify", "--strict",
                f'-R=identifier "{identifier}" and certificate leaf = H"{leaf}"', dest)
            run(*SUDO, "/usr/bin/cmp", "-s", source, dest)
        run(*SUDO, "/bin/chmod", "711", stage)
        yield helper
    finally:
        # Retain the protected executable and private reference on any unresolved journal.
        run(*SUDO, "/bin/rmdir", STATE)
        PENDING.unlink(missing_ok=True)
        for _, name, _ in binaries:
            run(*SUDO, "/bin/rm", "-f", stage / name)
        run(*SUDO, "/bin/rmdir", stage)


if __name__ == "__main__":
    main()
