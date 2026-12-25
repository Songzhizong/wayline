"""Explicit live experiments only. Never print network snapshots or signing identity."""
import os
from contextlib import contextmanager
from pathlib import Path
import re
import secrets
import select
import signal
import socket
import subprocess
import sys
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from verify import fixture, read, TIMEOUT

STATE = "/private/var/run/local.wayline.tunlab"
SUDO = ["/usr/bin/sudo", "-n"]
ROLES = ("creator", "receiver", "recover")
LIFETIME = ("helper", "expiry")
STARTUP = {"before": "core", "received": "core", "released": "core", "written": "app"}


def run(*args, expected=0, timeout=5, cwd=None):
    result = subprocess.run(args, cwd=cwd, capture_output=True, timeout=timeout)
    if result.returncode != expected:
        raise RuntimeError(f"{Path(args[0]).name} returned {result.returncode}, expected {expected}")
    return result.stdout


def scoped_exit_matches(baseline, lines):
    # Darwin may cache a scoped host clone of the original gateway route.
    # Only accept that exact egress. Never treat the clone as ours to delete.
    fields = tuple(line.strip() for line in lines
                   if line.strip().startswith((b"destination:", b"gateway:", b"interface:", b"mask:")))
    if fields == baseline:
        return True
    expected = tuple(x for x in baseline if x.startswith((b"gateway:", b"interface:")))
    flags = next((line.split(b"<", 1)[1].split(b">")[0].split(b",") for line in lines
                  if line.strip().startswith(b"flags: <")), [])
    return (len(expected) == 2 and fields == (b"destination: 192.0.2.12", *expected)
            and {b"UP", b"GATEWAY", b"HOST", b"WASCLONED", b"IFSCOPE"} <= set(flags)
            and not {b"REJECT", b"BLACKHOLE", b"STATIC"}.intersection(flags))


def snapshot(routed_interface=None, second=False, *, cache_baseline=None):
    def path(target):
        report = run("/sbin/route", "-n", "get", target)
        if cache_baseline is not None and target == "192.0.2.12" and scoped_exit_matches(cache_baseline, report.splitlines()):
            return cache_baseline
        fields = tuple(line.strip() for line in report.splitlines()
                       if line.strip().startswith((b"destination:", b"gateway:", b"interface:", b"mask:")))
        if not any(line.startswith(b"interface:") for line in fields):
            raise RuntimeError("incomplete route observation")
        return fields

    host = "198.51.100.12" if second else "192.0.2.12"
    table = run("/usr/sbin/netstat", "-rn", "-f", "inet")
    hosts = [line.split() for line in table.splitlines()
             if line.split()[:1] in ([host.encode()], [host.encode() + b"/32"])]
    target = path(host)
    if routed_interface:
        interface = routed_interface.encode("ascii")
        if (len(hosts) != 1 or len(hosts[0]) < 4 or hosts[0][3] != interface or
                b"interface: " + interface not in target or b"destination: " + host.encode() not in target):
            raise RuntimeError("host route or effective selection mismatch")
    elif hosts:
        if (cache_baseline is None or second or len(hosts) != 1 or len(hosts[0]) < 4 or
                not set(b"UGHWI") <= set(hosts[0][2]) or set(b"SRB").intersection(hosts[0][2]) or
                b"gateway: " + hosts[0][1] not in target or b"interface: " + hosts[0][3] not in target):
            raise RuntimeError("unexpected target host route")
    controls = (path("default"), path("198.51.100.13" if second else "192.0.2.13"), path("127.0.0.1"),
                run("/usr/sbin/scutil", "--dns"), run("/usr/sbin/scutil", "--proxy"))
    return target, controls


def exchange(index, policy, second=False):
    # Darwin IP_BOUND_IF confines even a stale route lookup to this utun.
    bound_if = 25
    for kind, sizes in ((socket.SOCK_STREAM, (16384,)), (socket.SOCK_DGRAM, (32, 1200))):
        with socket.socket(socket.AF_INET, kind) as client:
            client.settimeout(TIMEOUT)
            client.setsockopt(socket.IPPROTO_IP, bound_if, index)
            if client.getsockopt(socket.IPPROTO_IP, bound_if) != index:
                raise RuntimeError("interface binding failed")
            client.bind(("198.18.0.1", 0))
            try:
                client.connect(("198.51.100.12" if second else "192.0.2.12", 7443))
                for size in sizes:
                    data = secrets.token_bytes(size)
                    client.sendall(data)
                    if policy == "REJECT":
                        # Any byte, or even an empty UDP reply, invalidates rejection.
                        if client.recv(1) or kind == socket.SOCK_DGRAM:
                            raise RuntimeError("unexpected data on rejected flow")
                        break
                    reply = read(client, size) if kind == socket.SOCK_STREAM else client.recv(2048)
                    if reply != data:
                        raise RuntimeError("unexpected response")
            except (ConnectionError, EOFError, socket.timeout):
                if policy != "REJECT":
                    raise RuntimeError("echo failed: " + kind.name) from None


def check_evidence(lines, policy, counts):
    for proto in ("TCP", "UDP"):
        if f"matched {proto} {policy}".encode() not in lines or b"unexpected selection" in lines:
            raise RuntimeError("missing or unexpected Mihomo match: " + proto)
    expected = {} if policy == "REJECT" else {"control": 2, "tcp": 1, "tcp_bytes": 16384, "udp": 2}
    if counts != expected:
        raise RuntimeError("SOCKS5 or echo counter mismatch")
    print("PASS TUN TCP + UDP", policy, "controls", counts["control"],
          "TCP bytes", counts["tcp_bytes"], "UDP packets", counts["udp"])


@contextmanager
def application(fault):
    if not fault:
        yield None
        return
    mode = ["renew"] if fault in LIFETIME else []
    with subprocess.Popen([sys.executable, "-I", "-B", Path(__file__).with_name("app_peer.py"), *mode],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as app:
        try:
            yield app
        finally:
            app.stdin.close()


def verify_automatic(process, app, fault, recovery, session, stage, before, base):
    if app.poll() is not None or process.poll() is not None:
        raise RuntimeError("peer exited before injection")
    scenario = fault
    fault = STARTUP.get(scenario, scenario)
    started = time.monotonic()
    if fault == "app":
        app.kill()
        if app.wait(timeout=2) != -signal.SIGKILL:
            raise RuntimeError("unexpected app exit")
    else:
        app.stdin.write({"core": b"K", "channel": b"D", "helper": b"H", "expiry": b"S"}[fault])
        app.stdin.flush()
    # Do not invoke the independent recovery command until the verdict is fixed.
    if process.wait(timeout=10) != 0:
        raise RuntimeError("automatic recovery failed")
    expected = {"core": b"AUTO CORE\n", "helper": b"AUTO RESTART\n",
                "expiry": b"AUTO EXPIRED\n"}.get(fault, b"AUTO APP\n")
    if fault == "expiry" and time.monotonic() - started < 1.70:
        raise RuntimeError("premature expiry")
    if process.stdout.readline() != expected:
        raise RuntimeError("wrong disconnect or missing recovery acknowledgement")
    if fault != "app" and app.poll() is not None:
        raise RuntimeError("application did not survive")
    run(*recovery, "--check", session, cwd=stage)
    if set(socket.if_nameindex()) != before or snapshot() != base:
        raise RuntimeError("automatic recovery did not restore baseline")
    elapsed = time.monotonic() - started
    if elapsed >= 10:
        raise RuntimeError("automatic recovery exceeded deadline")
    print(f"PASS automatic {scenario} recovery including baseline checks in {elapsed:.3f}s", flush=True)


def foreign_change(stage, session, before, during, base):
    with subprocess.Popen([*SUDO, "./creator", "--foreign", session], cwd=stage,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as peer:
        if not select.select([peer.stdout], [], [], 5)[0] or peer.stdout.readline() != b"FOREIGN\n":
            raise RuntimeError("independent route change failed")
        added = set(socket.if_nameindex()) - during
        if len(added) != 1 or not next(iter(added))[1].startswith("utun"):
            raise RuntimeError("foreign interface not isolated")
        interface = next(iter(added))[1]
        changed = snapshot(interface)
        if changed[1] != base[1]:
            raise RuntimeError("control path changed")
        started = time.monotonic()
        with subprocess.Popen([*SUDO, "./recover", "--recover", session], cwd=stage,
                              stdout=subprocess.DEVNULL) as recovery:
            try:
                while set(socket.if_nameindex()) != before | added:
                    if time.monotonic() - started > 5 or recovery.poll() is not None:
                        raise RuntimeError("original tunnel did not detach independently")
                    time.sleep(0.02)
                # The peer still owns the target. Recovery may not erase the
                # journal, steal the route, or require us to delete a route.
                for _ in range(2):
                    if snapshot(interface) != changed or recovery.poll() is not None:
                        raise RuntimeError("foreign selection lost or premature success")
                print("PASS original tunnel detached, foreign /32 preserved, cleanup pending", flush=True)
            finally:
                peer.stdin.write(b"X")
                peer.stdin.flush()
            if peer.wait(timeout=3) or recovery.wait(timeout=11):
                raise RuntimeError("peer release or recovery failed")
        run(*SUDO, "./recover", "--check", session, cwd=stage)
        if snapshot() != base or set(socket.if_nameindex()) != before or time.monotonic() - started >= 10:
            raise RuntimeError("conflict cleanup did not restore baseline")
        print(f"PASS journal preserved then cleared, recovery including checks in {time.monotonic() - started:.3f}s")


def verify(stage, session, host, traffic=None, fault=None, previous=None):
    recovery = [*SUDO, "./recover"]
    run(*recovery, "--check", session, cwd=stage)
    run(*recovery, "--recover", session, cwd=stage)
    base = snapshot()
    if host and (b"destination: default" not in base[0] or
                 any(line.startswith(b"interface: utun") for line in base[0])):
        raise RuntimeError("target already has a specific or tunnel path")
    before = set(socket.if_nameindex())
    print("PASS empty journal and baseline", flush=True)
    startup = fault in STARTUP
    args = [fault] if startup else []
    if traffic:
        policy, port, counts = traffic
        args = [policy, str(port)]
    command = [*SUDO, "./creator", session, *args]
    if fault == "helper":
        command = [sys.executable, "-I", "-B", Path(__file__).resolve().with_name("supervisor.py"),
                   session, str(port)]
    automatic = False
    with application(fault) as app, subprocess.Popen(
                          command, cwd=stage,
                          stdin=app.stdout if app else None,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            if not select.select([process.stdout], [], [], 10)[0]:
                raise RuntimeError("receiver readiness timeout")
            expected = b"ROUTED\n" if host else b"READY\n"
            if startup:
                expected = f"PAUSED {fault}\n".encode()
            if process.stdout.readline() != expected:
                raise RuntimeError("handoff failed")
            during = set(socket.if_nameindex())
            added = during - before
            if len(added) != 1 or not next(iter(added))[1].startswith("utun") or before - during:
                raise RuntimeError("unexpected interface delta")
            # At "written" the creator still holds the transaction lock.
            if fault != "written":
                run(*recovery, "--check", session, expected=3, cwd=stage)
                run(*recovery, "--recover", str(uuid.uuid4()), expected=2, cwd=stage)
            interface = next(iter(added))[1] if host else None
            current = snapshot(interface)
            if current[1] != base[1] or (current[0] != base[0]) != host or set(socket.if_nameindex()) != during:
                raise RuntimeError("unexpected change during hold")
            if host:
                print("PASS single /32 via session utun, default, neighbor and loopback unchanged", flush=True)
            if previous:
                old, old_interface = previous
                if old == session:
                    raise RuntimeError("session was not rotated")
                run(*recovery, "--recover", old, expected=2, cwd=stage)
                run(*recovery, "--check", session, expected=3, cwd=stage)
                if snapshot(interface) != current or set(socket.if_nameindex()) != during:
                    raise RuntimeError("stale recovery changed new session")
                print("PASS actual prior session refused, utun name reused:", old_interface == interface)
            if fault == "expiry":
                time.sleep(2.25)
                if process.poll() is not None or snapshot(interface) != current:
                    raise RuntimeError("renewal did not preserve the active route")
            if traffic:
                exchange(next(iter(added))[0], policy)
            if previous:
                foreign_change(stage, session, before, during, base)
                automatic = True
            if fault:
                verify_automatic(process, app, fault, recovery, session, stage, before, base)
                automatic = True
            if not startup:
                print("PASS one utun, verified receiver, creator copies closed, stale UUID rejected", flush=True)
        finally:
            started = time.monotonic()
            try:
                if not automatic:
                    if fault:
                        print("FAIL automatic recovery not proven, invoking emergency recovery", file=sys.stderr)
                        if startup and process.poll() is None:
                            # Free a paused worker even if the observer failed before injection.
                            if app.poll() is None:
                                try:
                                    app.stdin.write(b"K")
                                    app.stdin.flush()
                                except BrokenPipeError:
                                    pass
                            process.wait(timeout=22)
                    run(*recovery, "--recover", session, cwd=stage, timeout=13)
                    print(f"Recovery command completed in {time.monotonic() - started:.3f}s")
            finally:
                out, errors = process.communicate(timeout=22)
                for line in errors.splitlines():
                    if re.fullmatch(rb"attached host=\d+ subnet=\d+ other=\d+", line):
                        print(line.decode("ascii"))
                    if line in (b"stack failure permission", b"stack failure invalid",
                                b"stack failure socket-option", b"stack failure init"):
                        print(line.decode("ascii"), file=sys.stderr)
                    if line.startswith(b"handoff failed at ") and line.split()[-1].isdigit():
                        print(line.decode("ascii"), file=sys.stderr)
        if process.returncode or out != (b"" if fault and automatic else b"RELEASED\n"):
            raise RuntimeError("receiver did not acknowledge revocation")
    if fault == "helper":
        if not {b"HOLDER RELEASED", b"DETACHED BEFORE RESTART"}.issubset(errors.splitlines()):
            raise RuntimeError("missing autonomous release evidence")
        print("PASS holder released before restart, fresh Helper verified and cleared pending journal")
    run(*recovery, "--recover", session, cwd=stage)
    if set(socket.if_nameindex()) != before or snapshot() != base:
        raise RuntimeError("baseline mismatch after recovery")
    if traffic:
        check_evidence(errors.splitlines(), policy, counts)
    print("PASS released, no residual, repeated recovery, target path restored, controls, DNS and proxy unchanged")
    return session, interface


def main(source, identity, mode, traffic=None, fault=None, previous=None):
    if os.geteuid() == 0:
        raise RuntimeError("ordinary user required")
    if (source.parent / "pending").exists():
        raise RuntimeError("previous run requires inspection")
    stage = Path(run(*SUDO, "/usr/bin/mktemp", "-d", "/private/var/run/tunlab.XXXXXXXX").decode().strip())
    session = str(uuid.uuid4())
    created = False
    recorded = False
    try:
        for role in ROLES:
            run(*SUDO, "/usr/bin/install", "-m", "755", "-o", "root", "-g", "wheel",
                source / role, stage / role)
            requirement = f'identifier "local.wayline.tunlab.{role}" and certificate leaf = H"{identity}"'
            run(*SUDO, "/usr/bin/codesign", "--verify", "--strict", "-R=" + requirement, stage / role)
            run(*SUDO, "/usr/bin/cmp", "-s", source / role, stage / role)
        run(*SUDO, "/bin/chmod", "711", stage)
        run(*SUDO, "/bin/mkdir", "-m", "700", STATE)
        created = True
        # Keep a private, local recovery reference if interrupted.
        with (source.parent / "pending").open("x") as reference:
            recorded = True
            reference.write(f"{stage}\n{session}\n")
        host = mode == "--live-mihomo-host" or fault == "written" or traffic is not None
        return verify(stage, session, host, traffic, fault, previous)
    finally:
        if created:
            try:
                run(*SUDO, "/bin/rmdir", STATE)
            except RuntimeError:
                print("Recovery pending. Protected tools retained. See .build/pending", file=sys.stderr)
                raise
            if recorded:
                (source.parent / "pending").unlink(missing_ok=True)
        run(*SUDO, "/bin/rm", "-f", *(stage / role for role in (*ROLES, "control")))
        run(*SUDO, "/bin/rmdir", stage)


if __name__ == "__main__":
    try:
        source, identity, mode = Path(sys.argv[1]).resolve(), sys.argv[2], sys.argv[3]
        if mode == "--live-mihomo-ownership":
            previous = None
            for _ in range(2):
                with fixture() as (address, counts):
                    previous = main(source, identity, mode, ("LAB", address[1], counts), previous=previous)
        elif mode == "--live-mihomo-lifetime":
            for fault in LIFETIME:
                print("Testing", fault, flush=True)
                with fixture() as (address, counts):
                    main(source, identity, mode, ("LAB", address[1], counts), fault)
        elif mode == "--live-mihomo-startup":
            for phase in STARTUP:
                print("Testing startup", phase, flush=True)
                main(source, identity, mode, fault=phase)
        elif mode == "--live-mihomo-faults":
            for fault in ("core", "app", "channel"):
                print("Testing", fault, flush=True)
                with fixture() as (address, counts):
                    main(source, identity, mode, ("LAB", address[1], counts), fault)
        elif mode == "--live-mihomo-traffic":
            for policy in ("LAB", "REJECT"):
                with fixture() as (address, counts):
                    main(source, identity, mode, (policy, address[1], counts))
        else:
            main(source, identity, mode)
    except RuntimeError as error:
        sys.exit(str(error))
