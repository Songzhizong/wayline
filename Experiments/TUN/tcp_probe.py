"""Build an isolated signed copy. Never rewrite the app, vendor tree or Go installation."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
CORE = HERE.parents[1] / "WaylineCore"


def replace_once(path, before, after, work):
    data = path.read_text()
    if data.count(before) != 1:
        raise RuntimeError("unexpected TCP instrumentation site")
    target = work / path.name
    target.write_text(data.replace(before, after))
    return str(target)


def build(app, work, leaf, network_changes=False):
    env = dict(os.environ, GOWORK="off", GOPROXY="off", GOFLAGS="", CGO_ENABLED="1",
               MACOSX_DEPLOYMENT_TARGET="15.0", CGO_CFLAGS="-O2 -g -mmacosx-version-min=15.0",
               CGO_LDFLAGS="-mmacosx-version-min=15.0")
    installed = subprocess.check_output(["go", "env", "GOROOT"], cwd=CORE, env=env).decode().strip()
    # The selected Go toolchain may itself reside in the read-only module cache.
    root = shutil.copytree(installed, work / "go", symlinks=True)
    env.update(GOROOT=str(root), GOTOOLCHAIN="local")
    net = root / "src/net"
    fd = net / "fd_unix.go"
    check = CORE / "tun_egress_darwin.go"
    probe = work / "probe.go"
    proof = json.dumps(str(work / "tcp-proof"))
    probe.write_text((HERE / "tcp/probe.go").read_text() + f"\nconst proofFile = {proof}\n")
    overlay = work / "overlay.json"
    files = {
        str(fd): replace_once(fd, "connectFunc(fd.pfd.Sysfd, ra)", "waylineConnect(fd.pfd.Sysfd, ra)", work),
        str(net / "wayline_socket_darwin.go"): str(HERE / "tcp/socket.go"),
        str(check): replace_once(check, "return socketExit(bound.Conn, exit, netip.AddrPort{})",
                                 "return socketExit(bound.Conn, exit, netip.AddrPort{}) && verifyTCPExit(ctx, direct, exit)", work),
        str(CORE / "wayline_probe_darwin.go"): str(probe),
    }
    if network_changes:
        network = CORE / "tun_network_darwin.go"
        watcher = CORE / "tun_darwin.go"
        replace_once(network, "return n, nil", "return sampleNetwork(n)", work)
        files[str(network)] = replace_once(work / network.name, "g.native.FindInterfaceName(singleTargetIP)",
                                           "sampleFinder(g.native.FindInterfaceName(singleTargetIP))", work)
        files[str(watcher)] = replace_once(watcher, "&& t.guard.current() {",
                                           "{ networkTick(rt, C.GoString(&name[0])); if !t.guard.current() {return}", work)
        files[str(CORE / "wayline_network_darwin.go")] = str(HERE / "tcp/network.go")
    overlay.write_text(json.dumps({"Replace": files}))
    output = work / "WaylineCore"
    subprocess.run([root / "bin/go", "build", "-tags=wayline_debug", "-mod=vendor", "-overlay", overlay, "-ldflags=-linkmode=external",
                    "-o", output, "."], env=env, cwd=CORE, check=True)
    return sign_copy(app, work, leaf, output)


def build_stalled(app, work, leaf, data_loss=False):
    if data_loss:
        src = CORE / "tun_health_darwin.go"
        marker = json.dumps(str(work / "drop-health"))
        replace_once(src, '"net/netip"', '"net/netip"; "os"', work)
        site = "_, _ = p.WriteBack("
        block = f"""
        if _, err := os.Stat({marker}); err == nil {{
            _ = os.WriteFile({marker}+".observed", []byte("dropped"), 0600)
            return
        }}
        """ + site
        path = replace_once(work / src.name, site, block, work)
        return build_overlay(app, work, leaf, src, path)

    # The release path alone stalls, bounded even if the test driver dies.
    src = CORE / "tun_darwin.go"
    marker = json.dumps(str(work / "closing"))
    block = f"""
    if t.lost != nil && os.WriteFile({marker}, []byte("closing"), 0600) == nil {{
        until := time.Now().Add(15 * time.Second)
        for time.Now().Before(until) {{
            if _, err := os.Stat({marker}); err != nil {{ break }}
            time.Sleep(50 * time.Millisecond)
        }}
    }}
    t.channel.Close()"""
    return build_overlay(app, work, leaf, src, replace_once(src, "t.channel.Close()", block, work))


def build_overlay(app, work, leaf, src, path):
    overlay = work / "overlay.json"
    overlay.write_text(json.dumps({"Replace": {str(src): path}}))
    output = work / "WaylineCore"
    subprocess.run(["go", "build", "-tags=wayline_debug", "-mod=vendor", "-overlay", overlay, "-ldflags=-linkmode=external",
                    "-o", output, "."], cwd=CORE, check=True,
                   env=dict(os.environ, GOWORK="off", GOPROXY="off", GOFLAGS="", CGO_ENABLED="1",
                            MACOSX_DEPLOYMENT_TARGET="15.0"))
    return sign_copy(app, work, leaf, output)


def sign_copy(app, work, leaf, output):
    copy = shutil.copytree(app, work / "Wayline.app", symlinks=True)
    core = copy / "Contents/Helpers/WaylineCore"
    output.replace(core)
    sign = ["/usr/bin/codesign", "--force", "--timestamp=none", "--sign", leaf]
    subprocess.run([*sign, "-i", "local.wayline.core.dev", core], check=True)
    (copy / "Contents/Resources/Core.sha256").write_bytes(hashlib.sha256(core.read_bytes()).digest())
    subprocess.run([*sign, "--options", "runtime", copy], check=True)
    return copy
