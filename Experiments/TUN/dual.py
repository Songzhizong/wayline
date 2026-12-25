"""Build a temporary signed writer with a barrier inside the second ADD.
The ordinary development Helper does all independent recovery.
"""
from pathlib import Path
import errno
import os
import platform
import select
import shutil
import subprocess
import socket
import uuid

from live import SUDO, run, snapshot

ROOT = Path(__file__).resolve().parents[2]
FAULTS = ("dual-partial", "dual-interrupt", "dual-conflict")
BARRIER = r'''
    if (!strcmp(row->target, targets[1])) {
        char mode;
        struct pollfd control = {.fd = STDIN_FILENO, .events = POLLIN};
        if (write(1, "B", 1) != 1 || poll(&control, 1, 3000) != 1 || read(0, &mode, 1) != 1) return -1;
        if (mode == 'X') _exit(72);
        if (mode == 'F') {
            if (write(1, "F", 1) != 1) return -1;
            return -1;
        }
        if (mode != 'C' && mode != 'W') return -1;
        bool result = run_route(args);
        if (write(1, result ? "A" : "E", 1) != 1) return -1;
        if (mode == 'W' && (poll(&control, 1, 3000) != 1 || read(0, &mode, 1) != 1 || mode != 'G'))
            return -1;
        return result ? 0 : -1;
    }
'''


def build(work, leaf):
    kit = Path("Packages/WaylineKit")
    sources = kit / "Sources"
    (work / sources).mkdir(parents=True)
    for module in ("WaylineNetworkValues", "WaylineProxyService", "WaylineHelper", "CWaylineTUN"):
        shutil.copytree(ROOT / sources / module, work / sources / module)
    (work / kit / "Package.swift").write_text("""// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "DualProbe", platforms: [.macOS(.v15)], targets: [
    .target(name: "WaylineNetworkValues"),
    .target(name: "WaylineProxyService", dependencies: ["WaylineNetworkValues"]),
    .executableTarget(name: "WaylineHelper", dependencies: ["WaylineProxyService", "CWaylineTUN"]),
    .target(name: "CWaylineTUN", linkerSettings: [.linkedLibrary("bsm"), .linkedFramework("Security")])
])
""")
    tun = work / sources / "CWaylineTUN"
    source = tun / "Session.c"
    code = source.read_text()
    marker = "    return run_route(args) ? 0 : -1;"
    if code.count(marker) != 1:
        raise RuntimeError("writer changed")
    worker = "            char beat;"
    if code.count(worker) != 1:
        raise RuntimeError("heartbeat changed")
    crash = """
            struct pollfd trigger = {.fd = STDIN_FILENO, .events = POLLIN};
            char byte;
            if (poll(&trigger, 1, 0) == 1 && read(0, &byte, 1) == 1 && byte == 'K')
                raise(SIGKILL);
"""
    source.write_text(code.replace(marker, BARRIER + marker).replace(worker, crash + worker))
    for item in ("Scripts/signing.py", "Scripts/embed-helper.sh", "Configuration/local.wayline.helper.dev.plist"):
        (work / item).parent.mkdir(exist_ok=True)
        shutil.copy2(ROOT / item, work / item)
    subprocess.run([work / "Scripts/embed-helper.sh", work], cwd=work, check=True,
                   env=dict(os.environ, WAYLINE_CONFIGURATION="debug", CONFIGURATION="Debug",
                            WAYLINE_SLICE=platform.machine()), stdout=subprocess.DEVNULL)
    peer = work / "competitor"
    run("xcrun", "clang", "-mmacosx-version-min=15.0", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
        "-I", tun, Path(__file__).with_name("competitor.c"), tun / "Routes.c", tun / "recovery.c", "-o", peer, timeout=30)
    run("/usr/bin/codesign", "-f", "--timestamp=none", "-o", "runtime", "-i",
        "local.wayline.tunlab.competitor", "-s", leaf, peer)
    return ((work / "Helpers/WaylineDevSvc", "writer", "local.wayline.helper.dev"),
            (peer, "competitor", "local.wayline.tunlab.competitor"))


def signal_from(process, allowed, timeout=2):
    if not select.select([process.stdout], [], [], timeout)[0]:
        raise RuntimeError("missing transaction barrier")
    signal = process.stdout.read(1)
    if not signal or signal not in allowed:
        raise RuntimeError("unexpected transaction barrier")
    return signal


def check_window(index, host):
    # Unbound source selection must not fall back to the original exit.
    # UDP connect only, no datagram on this socket.
    with socket.socket(type=socket.SOCK_DGRAM) as plain:
        try:
            plain.connect((host, 7443))
        except OSError as exc:
            if exc.errno != errno.ENETDOWN:
                raise
        else:
            if plain.getsockname()[0] != "198.18.0.1":
                raise RuntimeError("unbound lookup bypassed the staged host")

    # Never send via an unbound socket, including when checking a failed grant.
    with socket.socket(type=socket.SOCK_DGRAM) as udp, socket.socket() as tcp:
        for client in (udp, tcp):
            client.setsockopt(socket.IPPROTO_IP, 25, index)  # Darwin IP_BOUND_IF
            if client.getsockopt(socket.IPPROTO_IP, 25) != index:
                raise RuntimeError("window probe escaped tunnel")
            client.bind(("198.18.0.1", 0))
            client.settimeout(0.25)
        if tcp.connect_ex((host, 7443)) != errno.ENETDOWN:
            raise RuntimeError("TCP not blocked by link state")
        udp.connect((host, 7443))
        try:
            udp.send(b"before-commit")
        except OSError as exc:
            if exc.errno != errno.ENETDOWN:
                raise
        else:
            raise RuntimeError("datagram accepted before commit")


def window(owner, before, base, second, app, counts, paths):
    signal_from(owner, b"B", 15)
    [(index, name)] = set(socket.if_nameindex()) - before
    if not name.startswith("utun") or snapshot(name)[1] != base[1] or snapshot(second=True) != second:
        raise RuntimeError("expected first host only")
    check_window(index, "192.0.2.12")
    if counts or paths or select.select([app.stdout], [], [], 0)[0]:
        raise RuntimeError("premature runtime activity")
    return index, name


def resume(owner, before, base, second, app, counts, paths):
    index, name = window(owner, before, base, second, app, counts, paths)
    owner.stdin.write(b"W")
    owner.stdin.flush()
    signal_from(owner, b"A")
    if snapshot(name)[1] != base[1] or snapshot(name, second=True)[1] != second[1]:
        raise RuntimeError("expected both hosts before final readback")
    check_window(index, "192.0.2.12")
    check_window(index, "198.51.100.12")
    if counts or paths or select.select([app.stdout], [], [], 0)[0]:
        raise RuntimeError("activity before final readback")
    print("PASS ENETDOWN for TCP and UDP after first ADD and both hosts before readback", flush=True)
    owner.stdin.write(b"G")
    owner.stdin.flush()


def interrupt(mode, helper, grant, before, owner, app, counts, base, second, recovery, paths):
    index, name = window(owner, before, base, second, app, counts, paths)
    peer = None
    try:
        if mode == "dual-conflict":
            peer = subprocess.Popen([*SUDO, helper.parent / "competitor", grant],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            signal_from(peer, b"P")
        owner.stdin.write({"dual-conflict": b"C", "dual-interrupt": b"X", "dual-partial": b"F"}[mode])
        owner.stdin.flush()
        if peer:
            result = signal_from(owner, b"AE")
            print("second ADD command returned", "success" if result == b"A" else "failure", flush=True)
        elif mode == "dual-partial":
            signal_from(owner, b"F")
        if app.communicate(timeout=10)[0] or app.returncode != 1 or counts or paths:
            raise RuntimeError("partial transaction was acknowledged")
        if owner.wait(23) != {"dual-conflict": 3, "dual-interrupt": 4, "dual-partial": 1}[mode]:
            raise RuntimeError("unexpected transaction status")
        journal = "/private/var/run/local.wayline.tun/session"
        if mode != "dual-conflict":
            run(*SUDO, "/bin/test", "!", "-e", journal)
        else:
            run(*SUDO, "/bin/test", "-f", journal)
            run(*recovery, str(uuid.uuid4()), expected=2)
        if peer:
            if snapshot() != base or (index, name) in socket.if_nameindex():
                raise RuntimeError("first route not reclaimed")
            [(_, other)] = set(socket.if_nameindex()) - before
            if snapshot(other, second=True)[1] != second[1]:
                raise RuntimeError("foreign route lost")
            if peer.communicate(b"X", timeout=4)[0] or peer.returncode:
                raise RuntimeError("competing owner lost its route or journal")
        run(*recovery, grant, timeout=23)
    finally:
        if peer and peer.poll() is None:
            peer.stdin.close()
            peer.wait(5)
