"""Explicit development-profile acceptance. No production settings or selector writes."""
import ipaddress
import json
import os
from pathlib import Path
import select
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from runtime import APP, PENDING, RECOVERY_TIMEOUT, ROOT, STATE, SUDO, run, snapshot, staged

LOCAL = ROOT / "Local"
MODES = {
    "--check": ("check", "--check-default"),
    "--mismatch": ("ipv4", "--check-default"),
    "--dual": ("dual", "--dual-target"),
    "--dual-revoke": ("dual", "--dual-target"),
    "--dual-expire": ("dual", "--dual-target"),
    "--scoped": ("scoped", "--scoped-ipv4"),
    "--scoped-revoke": ("scoped", "--scoped-ipv4"),
    "--scoped-expire": ("scoped", "--scoped-ipv4"),
    "--scoped-mismatch": ("ipv4", "--scoped-ipv4"),
    "--default-ipv4": ("ipv4", "--default-ipv4"),
}


def copy_profile(work, leaf):
    bundle = work / "Wayline.app"
    root = work / "snapshot"
    root.mkdir(mode=0o700)
    for item in ("settings.json", "state.json", "Data", "Subscriptions", "DNS"):
        source = LOCAL / item
        if source.is_symlink():
            raise RuntimeError("unsafe profile path")
        if source.is_dir():
            shutil.copytree(source, root / item, symlinks=True)
        elif item.endswith(".json"):
            shutil.copyfile(source, root / item)
    for p in root.rglob("*"):
        if p.is_symlink() or not (p.is_dir() or p.is_file()):
            raise RuntimeError("unexpected snapshot entry")
        p.chmod(0o700 if p.is_dir() else 0o600)
    proxy = json.loads((root / "settings.json").read_bytes())["proxy"]
    port = proxy["mixedPort"]["port"]
    if proxy["allowLan"] or not proxy["mixedPort"]["enabled"] or not 1024 <= port <= 65535 or proxy.get("credentialID"):
        raise RuntimeError("require a private unauthenticated mixed listener for this probe")
    with socket.socket() as reserve:
        # The previous local controller connection can still be in TIME_WAIT.
        # A listening socket must still fail the bind. Never set SO_REUSEPORT.
        reserve.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        reserve.bind(("127.0.0.1", port))
    shutil.copytree(APP, bundle, symlinks=True)
    run("/usr/bin/plutil", "-replace", "WaylineDevelopmentRoot", "-string", root, bundle / "Contents/Info.plist")
    run("/usr/bin/codesign", "-f", "--timestamp=none", "-s", leaf, bundle, timeout=30)
    verify(bundle, leaf)
    return bundle, port


def verify(bundle, leaf):
    run("/usr/bin/codesign", "--verify", "--strict", "--deep",
        f'-R=identifier "local.wayline.app.dev" and certificate leaf = H"{leaf}"', bundle, timeout=30)


def https(app, port, claim):
    # Offline validation may still have a short-lived child. Wait for exactly
    # the grant receiver and DNS worker. Check roles, not only process names.
    expected = {"dual": b"run-dual-target-v1", "ipv4": b"run-default-ipv4-v1",
                "scoped": b"run-scoped-ipv4-v1"}[claim]
    deadline = time.monotonic() + 3
    while True:
        children = run("/usr/bin/pgrep", "-P", str(app.pid), "-x", "WaylineCore").splitlines()
        if len(children) == 2:
            break
        if len(children) < 2 or time.monotonic() >= deadline:
            raise RuntimeError("expected only the active core and DNS worker")
        time.sleep(0.1)
    roles = {}
    for child in children:
        args = run("/bin/ps", "-ww", "-p", child, "-o", "args=").split()
        if len(args) != 2 or not args[0].endswith(b"/WaylineCore"):
            raise RuntimeError("unexpected runtime child")
        roles[child] = args[1]
    owners = run("/usr/sbin/lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN", "-Fp").splitlines()
    listeners = {row[1:] for row in owners if row.startswith(b"p")}
    if (set(roles.values()) != {expected, b"dns-tun-v1"} or
            listeners != {pid for pid, role in roles.items() if role == expected}):
        raise RuntimeError("listener ownership mismatch")
    code = run("/usr/bin/curl", "-q", "--noproxy", "", "--proxy", f"http://127.0.0.1:{port}",
               "--max-time", "8", "-s", "-o", "/dev/null", "-w", "%{http_code}",
               "https://www.gstatic.com/generate_204", timeout=10)
    if code != b"204":
        raise RuntimeError("HTTPS probe failed")
    print("PASS development mixed listener HTTPS 204", flush=True)


def system_listener():
    fields = {}
    for line in run("/usr/sbin/scutil", "--proxy").splitlines():
        key, _, value = line.strip().partition(b" : ")
        if key in (b"HTTPEnable", b"HTTPSEnable", b"HTTPProxy", b"HTTPSProxy", b"HTTPPort", b"HTTPSPort"):
            fields[key] = value
    if (fields.get(b"HTTPEnable") != b"1" or fields.get(b"HTTPSEnable") != b"1" or
            fields.get(b"HTTPProxy") != b"127.0.0.1" or fields.get(b"HTTPSProxy") != b"127.0.0.1" or
            not fields.get(b"HTTPPort", b"").isdigit() or fields.get(b"HTTPPort") != fields.get(b"HTTPSPort")):
        raise RuntimeError("require existing loopback system proxy")
    port = int(fields[b"HTTPPort"])
    rows = run("/usr/sbin/lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN", "-Fp").splitlines()
    owners = {int(row[1:]) for row in rows if row.startswith(b"p")}
    if len(owners) != 1:
        raise RuntimeError("ambiguous system proxy listener")
    pid = owners.pop()
    if Path(run("/bin/ps", "-p", str(pid), "-o", "comm=").decode().strip()).name != "WaylineCore":
        raise RuntimeError("expected existing Wayline core")
    return port, pid, run("/bin/ps", "-p", str(pid), "-o", "ppid=,lstart=")


def verify_scoped(name, base, other, listener):
    if system_listener() != listener:
        raise RuntimeError("system proxy owner changed")
    for second, saved in ((False, base), (True, other)):
        # A bound diagnostic socket can leave a scoped host cache on the
        # physical exit. Compare ordinary selection independently of that cache.
        current = snapshot(second=second, cache_baseline=None if second else saved[0])
        if current != saved:
            raise RuntimeError("ordinary selection, system DNS or system proxy changed")
    for target in ("100.64.0.1", "198.51.100.13"):
        lines = run("/sbin/route", "-n", "get", "-ifscope", name, target).splitlines()
        fields = [line.strip() for line in lines]
        flags = next((set(line.partition(b"<")[2].partition(b">")[0].split(b",")) for line in fields
                      if line.startswith(b"flags:")), set())
        if (b"interface: " + name.encode() not in fields or b"destination: default" not in fields or
                not {b"UP", b"STATIC", b"IFSCOPE"} <= flags or
                {b"GATEWAY", b"REJECT", b"BLACKHOLE", b"HOST"}.intersection(flags)):
            raise RuntimeError("scoped default lookup mismatch")


def scoped_https(name, destination):
    # Bind and read back the interface before connecting. No proxy fallback.
    index = socket.if_nametoindex(name)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
        client.settimeout(7)
        client.setsockopt(socket.IPPROTO_IP, 25, index)  # Darwin IP_BOUND_IF
        client.bind(("198.18.0.1", 0))
        if not index or client.getsockopt(socket.IPPROTO_IP, 25) != index:
            raise RuntimeError("missing utun binding")
        client.connect((destination, 443))
        with ssl.create_default_context().wrap_socket(client, server_hostname="www.gstatic.com") as tls:
            tls.sendall(b"GET /generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nConnection: close\r\n\r\n")
            with tls.makefile("rb") as response:
                if response.readline(512).split()[1:2] != [b"204"]:
                    raise RuntimeError("scoped HTTPS failed")
    print("PASS utun-bound HTTPS 204", flush=True)


def verify_halves(name, controls):
    for ip in ("100.64.0.1", "198.51.100.12"):
        rows = run("/sbin/route", "-n", "get", ip).splitlines()
        if b"interface: " + name.encode() not in [line.strip() for line in rows]:
            raise RuntimeError("unexpected half-route selection")
    loop = run("/sbin/route", "-n", "get", "127.0.0.1")
    if (b"interface: lo0" not in [line.strip() for line in loop.splitlines()] or
            run("/usr/sbin/scutil", "--dns") != controls[3] or run("/usr/sbin/scutil", "--proxy") != controls[4]):
        raise RuntimeError("loopback, system DNS or proxy changed")


def exercise(mode, helper, bundle, port):
    claim, command = MODES[mode]
    grant = str(uuid.uuid4()).upper()
    listener = system_listener() if claim == "scoped" else None
    if mode == "--scoped":
        destination = socket.getaddrinfo("www.gstatic.com", 443, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
        if not ipaddress.ip_address(destination).is_global:
            raise RuntimeError("unexpected HTTPS destination")
    base, other = snapshot(), snapshot(second=True)
    before = set(socket.if_nameindex())
    if base[0] != other[0] or b"destination: default" not in base[0] or any(
            x.startswith(b"interface: utun") for x in base[0]):
        raise RuntimeError("unexpected original path")
    app = subprocess.Popen([bundle / "Contents/MacOS/Wayline", "-ProfileTUN"],
                           stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    owner = None
    recovery = [*SUDO, helper, "--recover-tun", grant]
    try:
        PENDING.write_text(f"{helper}\n{grant}\n")
        owner = subprocess.Popen([*SUDO, helper, command, grant, str(os.getuid()), str(app.pid)],
                                 stdin=subprocess.DEVNULL)
        endpoint = Path(STATE + "." + grant)
        deadline = time.monotonic() + 5
        while not endpoint.is_socket() or endpoint.stat().st_uid != os.getuid():
            if owner.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError("grant unavailable")
            time.sleep(0.02)
        app.stdin.write(f"{claim} {grant}\n".encode())
        app.stdin.flush()
        if not select.select([app.stdout], [], [], 35)[0]:
            raise RuntimeError("profile timeout")
        event = app.stdout.readline()
        if command == "--check-default" or mode == "--scoped-mismatch":
            result = owner.wait(20)
            if event or app.wait(6) != 1 or result not in ((1,) if mode in ("--mismatch", "--scoped-mismatch") else (5, 6, 7, 8)):
                raise RuntimeError(f"unexpected check result {result}, app={app.poll()}")
            print({1: "PASS default claim rejected by narrower helper", 5: "PASS admission sample only",
                   6: "BLOCK network baseline", 7: "BLOCK concurrent runtime or incomplete process evidence",
                   8: "BLOCK network baseline and runtime exclusivity"}[result])
        else:
            if event != b"profile-ready\n":
                raise RuntimeError(f"profile not ready, app={app.wait(5)}, helper={owner.poll()}")
            added = set(socket.if_nameindex()) - before
            if len(added) != 1 or not next(iter(added))[1].startswith("utun"):
                raise RuntimeError("unexpected interface")
            name = next(iter(added))[1]
            if claim == "dual" and (snapshot(name)[1] != base[1] or snapshot(name, True)[1] != other[1]):
                raise RuntimeError("control path changed")
            if claim == "ipv4":
                verify_halves(name, base[1])
            if listener:
                verify_scoped(name, base, other, listener)
            run(*SUDO, helper, "--recover-tun", str(uuid.uuid4()), expected=2)
            if mode in ("--dual-expire", "--scoped-expire"):
                start = time.monotonic()
                if owner.wait(35 + RECOVERY_TIMEOUT) or time.monotonic() - start < 24:
                    raise RuntimeError("unexpected lease duration or incomplete automatic recovery")
                stop = b"revoked\n"
            elif mode in ("--dual-revoke", "--scoped-revoke"):
                run(*recovery, timeout=RECOVERY_TIMEOUT)
                stop = b"revoked\n"
            else:
                if listener:
                    scoped_https(name, destination)
                    verify_scoped(name, base, other, listener)
                https(app, port, claim)
                if listener:
                    verify_scoped(name, base, other, listener)
                if claim == "ipv4":
                    verify_halves(name, base[1])
                stop = b"stop\n"
            extra = app.communicate(stop, timeout=10)[0]
            result = owner.wait(RECOVERY_TIMEOUT)
            # The independent revoker holds the directory lock until detach.
            # The original worker may report pending while that lock is held.
            if extra or app.returncode or result not in ((0, 3) if mode in ("--dual-revoke", "--scoped-revoke") else (0,)):
                raise RuntimeError(f"unverified stop: app={app.returncode}, helper={result}")
            run(*SUDO, "/bin/test", "!", "-e", STATE + "/session")
            print("PASS independent recovery" if result == 3 else "PASS clean stop")
    finally:
        if app.poll() is None:
            app.kill()
            app.wait(5)
        if owner:
            owner.wait(RECOVERY_TIMEOUT)
            run(*recovery, timeout=RECOVERY_TIMEOUT)
    if snapshot() != base or snapshot(second=True) != other or set(socket.if_nameindex()) != before:
        raise RuntimeError("network baseline changed")
    if listener and system_listener() != listener:
        raise RuntimeError("system proxy owner changed after stop")
    print("PASS profile", mode, "network restored")
    return 2 if mode == "--check" and result != 5 else 0


def main(mode):
    if not os.getuid() or PENDING.exists() or mode not in MODES:
        raise SystemExit("require one explicit profile mode and no pending recovery")
    os.umask(0o077)
    leaf = run(sys.executable, "-I", ROOT / "Scripts/signing.py").decode().strip()
    verify(APP, leaf)
    files = [LOCAL / name for name in ("settings.json", "state.json")]
    saved = [f.read_bytes() for f in files]
    with tempfile.TemporaryDirectory() as tmp:
        bundle, port = copy_profile(Path(tmp), leaf)
        binaries = [(APP / "Contents/Helpers/WaylineDevSvc", "WaylineDevSvc", "local.wayline.helper.dev")]
        with staged(binaries, leaf) as helper:
            status = exercise(mode, helper, bundle, port)
    if saved != [f.read_bytes() for f in files]:
        raise RuntimeError("development settings or selections changed")
    print("PASS original development settings and selections unchanged")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) == 2 else ""))
