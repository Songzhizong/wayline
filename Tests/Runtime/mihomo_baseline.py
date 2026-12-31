"""T01–T20. All cases and the additional HTTP checks are mandatory."""
import argparse
import base64
from contextlib import contextmanager
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import socket
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time

import run
from loopback import DOMAIN, HOST, Lab, bind, connect, port, read

OWNER = "00000000-0000-4000-8000-000000000001"
ALTERNATE = "route.example.org"
OFFLINE = "(version 1)(allow default)(deny network*)"
MATRIX = {f"T{i:02}" for i in range(1, 21)}
TESTS = MATRIX | {"HTTP"}
# Auxiliary checks such as T09/503 must not stand in for the actual T09 exit.
REQUIRED = {
    "T04": {"inherited", HOST, "10.0.0.1", "test", "test.local"},
    "T08": {"mark", "protocol", "clear", "clear-alias", "dialer"},
    "T17": {"go"},
    "T18": {"go", "external_provider"},
    "T19": {"go", "relay"} | {f"{kind}/{key}" for kind in ("static", "inline", "file")
                              for key in ("server", "SERVER", "SeRvEr", "exact")},
    "T20": {"go"},
    "HTTP": {"remote", "single", "local", "header", "proxy", "builtin",
             "direct", "node", "group", "rules", "self", "unavailable", "removed"},
}
observed = set()


def check_coverage(required):
    missing = []
    for case in sorted(TESTS):
        if case in REQUIRED:
            missing.extend(sorted({f"{case}/{part}" for part in REQUIRED[case]} - observed))
        elif case not in observed:
            missing.append(case)
    requested = [name for name in missing if name.split("/")[0] in required]
    if requested:
        raise SystemExit("Missing required cases: " + ", ".join(requested))
    if missing:
        raise SystemExit("Missing cases: " + ", ".join(missing))


def record(case, actual, target):
    if actual != target:
        raise AssertionError((case, actual, target))
    observed.add(case)
    print(f"PASS {case} {actual}")


def encoded(obj):
    return json.dumps(obj).encode() + b"\n"


def sandbox(binary, *args, policy=run.SANDBOX):
    return ["/usr/bin/sandbox-exec", "-p", policy, work / binary, *args]


def env(root):
    return dict(HOME=str(root), TMPDIR=str(root), PATH="/usr/bin:/bin")


def compile_source(root, source, origin="https://example.org/source", pin=None):
    settings = dict(env(root), WAYLINE_POOL_ID=OWNER, WAYLINE_POOL_PORT=str(run.mixed),
                    WAYLINE_POOL_ROOT=str(root))
    if source.get("find-process-mode") == "off":
        settings["WAYLINE_POOL_PROCESS"] = "off"
    if origin:
        settings["WAYLINE_POOL_ORIGIN"] = origin
    if pin:
        settings["WAYLINE_POOL_PIN"] = pin
    return subprocess.check_output(sandbox("fixture", "--baseline"), input=encoded(source),
                                   cwd=root, env=settings, timeout=12)


def report(root, data, command="check", binary="core"):
    result = subprocess.run(sandbox(binary, command, policy=OFFLINE), input=data, cwd=root,
                            env=env(root), stdout=subprocess.PIPE, timeout=10)
    value = json.loads(result.stdout)
    assert result.returncode == (0 if value["valid"] else 1)
    assert value["mihomoVersion"] == "v1.19.36"
    if value["valid"]:
        return value
    error, = value["diagnostics"]
    return error["code"] + "/" + error.get("section", "")


@contextmanager
def reference(root, source, timeout=10):
    cfg = dict(source, **{"mode": "rule", "log-level": "silent", "mixed-port": run.mixed,
                          "geox-url": dict(geoip="", mmdb="", geosite="", asn="")})
    with subprocess.Popen(sandbox("native", "run"), cwd=root, env=env(root),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        try:
            proc.stdin.write(encoded(cfg))
            proc.stdin.flush()
            assert select.select([proc.stdout], [], [], timeout)[0], "upstream startup timeout"
            assert proc.stdout.readline().strip() == b"ready", "upstream startup failed"
            yield
        finally:
            proc.stdin.close()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise
        assert proc.returncode == 0


def node(name):
    return dict(name=name, type="socks5", server=HOST, port=run.lab.a if name == "A" else run.lab.b)


def check_options():
    def check(case, source, invalid=False):
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            native = subprocess.check_output(sandbox("native", "check", policy=OFFLINE),
                input=encoded(source), cwd=root, env=env(root), timeout=10).strip()
            assert native == (b"invalid" if invalid else b"valid"), case
            data = compile_source(root, source)
            result = report(root, data)
            assert report(root, data, binary="loop") == result, case
            if invalid:
                assert result == "invalid_proxy/proxies", result
                print(f"PASS {case} native=invalid core={result}")
                return
            actual = "valid" if isinstance(result, dict) else result
            record(case, actual, "valid")

    def proxy(fields):
        return {"proxies": [fields], "rules": ["MATCH,A"]}

    wg = dict(node("A"), type="wireguard", ip="192.0.2.2")
    for key in ("private-key", "public-key"):
        wg[key] = base64.b64encode(os.urandom(32)).decode()
    check("control/WireGuard", proxy(wg))
    check("control/bad-key", proxy({**wg, "private-key": "bad"}), invalid=True)
    check("T01", proxy({**wg, "remote-dns-resolve": False}))
    check("T02", proxy({**wg, "remote-dns-resolve": True, "dns": ["192.0.2.3"]}))
    http = dict(node("A"), type="http")
    check("control/HTTP", proxy(http))
    check("control/disabled-adapter", proxy(dict(name="A", type="tailscale")), invalid=True)
    check("control/dns", proxy(dict(name="A", type="dns")))
    inline = pool()
    inline["proxy-providers"]["Pool"] = dict(type="inline", payload=[{**wg, "remote-dns-resolve": False}],
        override={"routing-mark": 25}, **{"health-check": {"enable": True, "url": "http://test.local/204"}})
    inline["proxy-groups"][0]["type"] = "url-test"
    check("T04/inherited", inline)
    check("T03", proxy({**http, "routing-mark": 25}))
    for host in ("example.org", HOST, "10.0.0.1", "test", "test.local"):
        group = dict(name="Pick", type="url-test", proxies=["A"], interval=300,
                     url=f"http://{host}:{run.lab.target}/204")
        cfg = {"proxies": [node("A")], "proxy-groups": [group], "rules": ["MATCH,Pick"]}
        if host == "example.org":
            check("control/public", cfg)
        else:
            check("T04/" + host, cfg)


def pool():
    return {"proxy-providers": {"Pool": dict(type="file", path="pool.yaml", filter="^A$")},
            "proxy-groups": [dict(name="Pick", type="select", use=["Pool"])],
            "rules": ["MATCH,Pick"]}


def download_checks():
    # Additional phase 4 preflight examples. No download is attempted here.
    local = "http://localhost"
    feed = "http://127.0.0.1:8080"
    for case, origin, address, options in [
        ("control/cross-port", local, feed, {}),
        ("HTTP/remote", "https://example.org", feed, {}),
        ("HTTP/single", "http://test", "http://test", {}),
        ("HTTP/local", "http://test.local", "http://test.local:8080", {}),
        ("HTTP/header", local, feed, {"header": {"Host": ["example.org"]}}),
        ("HTTP/proxy", local, feed, {"proxy": "A"}),
        ("HTTP/builtin", local, feed, {"proxy": "COMPATIBLE"}),
    ]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            source = pool()
            source["proxies"] = [node("A")]
            source["proxy-providers"]["Pool"] = dict(type="http", url=address + "/feed", **options)
            data = compile_source(root, source, origin + "/source")
            if data.startswith(b"compile:"):
                actual = data.strip().decode()
            else:
                result = report(root, data)
                actual = "valid" if isinstance(result, dict) else result
            record(case, actual, "valid")


def download_routes():
    hits = []

    class Feed(BaseHTTPRequestHandler):
        def do_GET(self):
            path = run.lab.paths.get(("tcp", self.client_address[1]), "DIRECT")
            hits.append((path, self.headers.get_all("X-Test"), self.headers["User-Agent"], self.headers["Host"]))
            if self.path in ("/start", "/next"):
                self.send_response(302)
                self.send_header("Location", "/next" if self.path == "/start"
                                 else f"http://localhost:{self.server.server_port}/feed")
                self.end_headers()
                return
            self.send_response(206)
            self.end_headers()
            self.wfile.write(base64.b64encode(f"socks5://{HOST}:{run.lab.a}#A".encode()))

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer((HOST, 0), Feed) as server:
        run.lab.feed = server.server_port
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            base = f"{HOST}:{server.server_port}"
            for case, proxy, expected in [
                ("direct", "DIRECT", "DIRECT"), ("node", "A", "A"), ("group", "Relay", "B"),
                ("rules", None, "B"), ("self", "Pick", "B"), ("unavailable", "Dead", None),
                ("removed", "Relay", None)
            ]:
                source = pool()
                source["proxies"] = [node("A"), node("B"), dict(node("Dead"), port=run.lab.dead)]
                source["proxy-groups"].insert(0, dict(name="Relay", type="select", proxies=["B", "A"]))
                source["rules"].insert(0, f"DST-PORT,{server.server_port}," + ("B" if not proxy else "REJECT"))
                opts = dict(type="http", url=f"http://{base}/feed",
                            header={"X-Test": ["one", "two"], "Host": ["example.org"], "User-Agent": ["sample"]})
                if case == "direct":
                    opts["url"] = f"http://{base}/start"
                if proxy:
                    opts["proxy"] = proxy
                if case == "self":
                    opts["payload"] = [dict(node("B"), name="Seed")]
                source["proxy-providers"]["Pool"] = opts
                for mode in ("native", "preview", "runtime"):
                    if case == "removed" and mode == "native":
                        continue
                    with TemporaryDirectory(dir=work) as tmp:
                        root = Path(tmp)
                        hits.clear()
                        attempts = len(run.lab.attempts)
                        if mode == "native":
                            with reference(root, source):
                                if expected:
                                    run.probe("A", DOMAIN)
                        else:
                            data = compile_source(root, source, pin="removed" if case == "removed" else None)
                            assert not data.startswith((b"compile:", b"compose:", b"stage:")), (case, data[:32])
                            if mode == "preview":
                                result = json.loads(subprocess.check_output(sandbox("core", "preview"),
                                    input=data, cwd=root, env=env(root), timeout=12))
                                assert result["valid"], result["diagnostics"]
                                assert any(g["Failed"] for g in result["groups"].values()) == (expected is None)
                                members = [m for g in result["groups"].values() for m in g["Members"]
                                           if m["Provider"].startswith("wl_pd_")]
                                if expected:
                                    member, = members
                                    key = (member["Provider"] + "\0A").encode()
                                    assert member["Name"] == "A" and member["ID"] == "wl_pick_" + sha256(key).hexdigest() + "." + member["Provider"]
                                else:
                                    assert not members
                            else:
                                with run.core(data):
                                    if expected:
                                        run.probe("A", DOMAIN)
                                    else:
                                        assert any(g["Failed"] for g in run.api("/wayline/groups").values())
                        # One-shot previews have no live routing rules.
                        via = "DIRECT" if mode == "preview" and proxy is None else expected
                        hosts = [base, base, f"localhost:{server.server_port}"] if case == "direct" else [base]
                        want = [(via, ["one", "two"], "sample", host) for host in hosts] if via else []
                        assert hits == want, (case, mode, hits)
                        if case == "unavailable":
                            assert any(a[0] == "dead" for a in run.lab.attempts[attempts:])
                observed.add("HTTP/" + case)
                print("PASS HTTP/" + case, expected or "no delivery")
        finally:
            server.shutdown()
            run.lab.feed = None


def write_pool(root, data):
    directory = root / OWNER / "Providers"
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "pool.yaml").write_bytes(data)
    (root / "pool.yaml").write_bytes(data)


def preview(root, data, expected="A", binary="core"):
    reply = report(root, data, "preview", binary)
    if isinstance(reply, str):
        return reply
    group, = reply["groups"].values()
    if group["Failed"]:
        assert not group["Members"]
        return "empty/failed"
    member, = group["Members"]
    assert member["Name"] == expected
    return member["ID"]


def native_members(root, source):
    return json.loads(subprocess.check_output(sandbox("native", "members", policy=OFFLINE),
        input=encoded(source), cwd=root, env=env(root), timeout=10))


def collections():
    normal = encoded({"proxies": [node("A")]})
    uri = f"socks5://{HOST}:{run.lab.a}#A\n".encode()
    for case, content in [
        ("control/YAML", normal), ("T05", normal), ("T06", uri),
        ("T07", base64.b64encode(uri)),
        ("T03/dynamic", encoded({"proxies": [{**node("A"), "routing-mark": 25}]})),
        ("T08/mark", encoded({"proxies": [node("A"), {**node("B"), "routing-mark": 25}]})),
        ("T08/protocol", encoded({"proxies": [node("A"), dict(node("B"), type="invalid")]})),
        ("T08/clear", encoded({"proxies": [{**node("A"), "dialer-proxy": "Missing"}]})),
        ("T08/clear-alias", encoded({"proxies": [dict(node("A"), dialer_proxy="Missing")]})),
        ("T08/dialer", encoded({"proxies": [node("A"), {**node("B"), "dialer-proxy": "Missing"}]})),
    ]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            source = pool()
            if case == "T05":
                source["proxy-providers"]["Pool"]["health-check"] = {
                    "enable": False, "url": f"http://{HOST}:{run.lab.target}/204"}
            if case in ("T08/clear", "T08/clear-alias"):
                source["proxy-providers"]["Pool"]["override"] = {"dialer-proxy": ""}
            write_pool(root, content)
            assert native_members(root, source) == [["A", "Socks5"]]
            with reference(root, source):
                run.probe("A", DOMAIN)
            data = compile_source(root, source)
            actual = preview(root, data)
            if case == "T05":
                assert preview(root, data, binary="loop") == actual
            with run.core(data):
                run.probe("A", DOMAIN)
            record(case, "A" if actual.startswith("wl_pick_") else actual, "A")

    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        source = pool()
        source["proxy-providers"]["Pool"].update(filter="^A$`^B$", override={"additional-prefix": "N-"})
        write_pool(root, encoded({"proxies": [dict(node("B"), type="http"), node("A"),
                                                dict(node("B"), name="A"), dict(node("B"), name=123)]}))
        expected = native_members(root, source)
        assert expected == [["N-A", "Socks5"], ["N-B", "Http"]], expected
        with reference(root, source):
            run.probe("A", DOMAIN)
        data = compile_source(root, source)
        group, = report(root, data, "preview")["groups"].values()
        assert [[m["Name"], m["Kind"]] for m in group["Members"]] == expected
        with run.core(data):
            run.probe("A", DOMAIN)
        print("PASS T08/segments mixed protocols, renamed members and first duplicate")

    # Native Hysteria rejects a zero upload rate. Exercise both directions of override.
    for original, replacement in [("0", "10"), ("10", "0")]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            source = pool()
            write_pool(root, encoded({"proxies": [dict(node("A"), type="hysteria", up=original, down="10")]}))
            assert bool(native_members(root, source)) == (original == "10")
            source["proxy-providers"]["Pool"]["override"] = {"up": replacement}
            data = compile_source(root, source)
            if replacement == "10":
                assert native_members(root, source) == [["A", "Hysteria"]]
                assert preview(root, data).startswith("wl_pick_")
            else:
                assert native_members(root, source) is None
                assert preview(root, data) == "empty/failed"
                with run.core(data):
                    run.probe("")
            print(f"PASS T08/override up {original} -> {replacement}")

    for label, invalid in [
        ("empty-filter", encoded({"proxies": [node("B")]})),
        ("bad-protocol", encoded({"proxies": [dict(node("A"), type="invalid")]})),
        ("malformed", b"proxies: ["),
        ("bad-member", encoded({"proxies": [dict(node("A"), type="wireguard", ip="192.0.2.2",
            **{"private-key": "bad", "public-key": base64.b64encode(os.urandom(32)).decode()})]})),
    ]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            write_pool(root, invalid)
            assert native_members(root, pool()) is None, label
            data = compile_source(root, pool())
            assert preview(root, data) == "empty/failed"
            with run.core(data):
                group, = run.api("/wayline/groups").values()
                assert group["Failed"] and not group["Members"]
                run.probe("")
            print(f"PASS control/{label} native empty fallback")


def node_dns():
    host = "cold.example.org"
    dns = {"enable": True, "proxy-server-nameserver-policy": {host: f"tcp://{HOST}:{run.lab.smart}"}}
    for kind in ("static", "inline", "file"):
        for fields in [{"server": host}, {"SERVER": host}, {"SeRvEr": host},
                       {"SERVER": "other.example.org", "server": host}]:
            with TemporaryDirectory(dir=work) as tmp:
                root = Path(tmp)
                member = dict(name="A", type="socks5", port=run.lab.a, **fields)
                source = pool()
                if kind == "static":
                    source = {"proxies": [member], "rules": ["MATCH,A"]}
                elif kind == "inline":
                    source["proxy-providers"]["Pool"] = dict(type="inline", payload=[member])
                else:
                    write_pool(root, encoded({"proxies": [member]}))
                data = compile_source(root, dict(source, dns=dns))
                before = len(run.lab.dns_ports)
                with run.core(data):
                    run.probe("A", DOMAIN)
                assert set(run.lab.dns_ports[before:]) == {run.lab.smart}
                key = "exact" if len(fields) > 1 else next(iter(fields))
                observed.add(f"T19/{kind}/{key}")
        print(f"PASS T19/{kind} server aliases and exact key priority via source DNS to A")

    with TemporaryDirectory(dir=work) as tmp:
        member = dict(name="B", type="socks5", SERVER=host, port=run.lab.b, **{"dialer-proxy": "A"})
        data = compile_source(Path(tmp), dict(dns=dns, proxies=[node("A"), member], rules=["MATCH,B"]))
        before = len(run.lab.dns_paths)
        with run.core(data):
            run.probe("AB", DOMAIN)
        assert len(run.lab.dns_paths) == before
        observed.add("T19/relay")
        print("PASS T19/relay A resolves the B endpoint without source DNS")


def empty_fallback_relay():
    source = pool()
    source["proxies"] = [node("A"), {**node("B"), "dialer-proxy": "Relay"}]
    pick, = source["proxy-groups"]
    pick.update({"filter": "^Missing$", "empty-fallback": "B"})
    source["proxy-groups"].insert(0, dict(name="Relay", type="select", proxies=["A"]))
    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        write_pool(root, encoded({"proxies": [node("A")]}))
        with run.core(compile_source(root, source, pin="removed"), failure="provider_selection"):
            pass

    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        write_pool(root, encoded({"proxies": [node("A")]}))
        source["proxy-groups"].append(dict(name="Parent", type="select", proxies=["A", "Pick"]))
        source["rules"] = ["MATCH,Parent"]
        with run.core(compile_source(root, source, pin="removed")):
            groups = run.api("/wayline/groups")
            empty, relay, parent = sorted(groups, key=lambda key: len(groups[key]["Members"]))
            assert not groups[empty]["Members"] and not groups[empty]["Current"] and not groups[empty]["Failed"]
            before = run.api("/wayline/selections")
            assert not before[empty] and not before[relay] and before[parent] == groups[parent]["Members"][0]["ID"]
            generation = run.api("/configs")["wayline-generation"]
            run.probe("A", DOMAIN)
            run.api("/proxies/" + parent, "PUT", {"name": empty}, 400)
            assert run.api("/configs")["wayline-generation"] == generation
            assert run.api("/wayline/selections") == before
            run.probe("A", DOMAIN)
            run.api("/proxies/" + relay, "PUT", {"name": groups[relay]["Members"][0]["ID"]}, 204)
            run.api("/proxies/" + parent, "PUT", {"name": empty}, 204)
            assert run.api("/wayline/selections")[parent] == empty
            run.probe("AB", DOMAIN)

    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        write_pool(root, encoded({"proxies": [node("A")]}))
        pick["filter"] = "^A$"
        source["rules"] = ["MATCH,Pick"]
        with run.core(compile_source(root, source, pin="removed")):
            run.probe("A", DOMAIN)
        print("PASS T10/empty-fallback cold refusal, unchanged parent, relay repair and nonempty group")


def selections():
    empty_fallback_relay()

    # The declared fallback may use a source-local relay. Downloaded rows
    # with the same name have no such binding.
    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        source = pool()
        source["proxies"] = [node("A")]
        member = {**node("B"), "dialer-proxy": "A"}
        source["proxy-providers"]["Pool"].update(filter="^B$", payload=[member])
        write_pool(root, b"proxies: [")
        with reference(root, source):
            run.probe("AB", DOMAIN)
        data = compile_source(root, source)
        assert preview(root, data, "B").startswith("wl_pick_")
        with run.core(data):
            run.probe("AB", DOMAIN)
        write_pool(root, encoded({"proxies": [dict(member, port=run.lab.dead)]}))
        with run.core(data):
            run.probe("AB", DOMAIN)
        print("PASS T08/fallback source-local relay and rejected unbound update")

    # Pin the relay (the fixture's first group), leaving the pool selector
    # on its native default. Only the selected branch needs the relay.
    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        source = pool()
        source["proxies"] = [node("A")]
        source["proxy-groups"].insert(0, dict(name="Relay", type="select", proxies=["A"]))
        source["proxy-providers"]["Pool"].update({"filter": "^B$", "dialer-proxy": "Relay"})
        write_pool(root, f"socks5://{HOST}:{run.lab.b}#B\n".encode())
        with run.core(compile_source(root, source, pin="removed"), failure="provider_selection"):
            pass
    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        write_pool(root, f"socks5://{HOST}:{run.lab.b}#B\n".encode())
        source["proxy-groups"][1]["proxies"] = ["A"]
        with run.core(compile_source(root, source, pin="removed")):
            groups = run.api("/wayline/groups")
            pick, relay = sorted(groups, key=lambda key: -len(groups[key]["Members"]))
            first, second = groups[pick]["Members"]
            assert second["Name"] == "B" and not groups[relay]["Current"]
            run.api("/proxies/" + pick, "PUT", {"name": second["ID"]}, 400)
            assert run.api("/wayline/selections")[pick] == first["ID"]
            run.probe("A", DOMAIN)
            run.api("/proxies/" + relay, "PUT", {"name": groups[relay]["Members"][0]["ID"]}, 204)
            run.api("/proxies/" + pick, "PUT", {"name": second["ID"]}, 204)
            run.probe("AB", DOMAIN)
        print("PASS T10/relay stale dependency, rejected switch and live repair")

    # Save a real provider-scoped ID. Only the member list changes on restart.
    source = pool()
    del source["proxy-providers"]["Pool"]["filter"]
    source["proxies"] = [node("A")]
    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        write_pool(root, encoded({"proxies": [node("B")]}))
        pin = preview(root, compile_source(root, source), expected="B")
        assert pin.startswith("wl_pick_")
    for case, used, saved in [("control/pinned", True, pin), ("control/unpinned", False, None),
                              ("T09", False, pin), ("T10", True, pin)]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            source["rules"] = ["MATCH,Pick" if used else "MATCH,A"]
            members = [dict(node("A"), name="Replacement")]
            if case == "control/pinned":
                members.append(node("B"))
            write_pool(root, encoded({"proxies": members}))
            data = compile_source(root, source, pin=saved)
            try:
                with run.core(data):
                    group, = run.api("/wayline/groups").values()
                    if case == "control/pinned":
                        assert group["Current"] == pin
                    elif saved:
                        assert group["Current"] == group["Members"][0]["ID"]
                        assert list(run.api("/configs")["wayline-resets"].values()) == [pin]
                    actual = route()
            except run.StartupFailure as failure:
                actual = str(failure)
            target = "B" if case == "control/pinned" else "A"
            record(case, actual, target)

    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        source = {"proxies": [node("A"), node("B")],
                  "proxy-groups": [dict(name="Spare", type="select", proxies=["B"])],
                  "rules": ["MATCH,A"]}
        data = compile_source(root, source, pin="removed")
        with run.core(data):
            group, = run.api("/wayline/groups").values()
            assert not group["Current"] and len(group["Members"]) == 1
            record("T09/static", route(), "A")


class Rules(BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == "/rules"
        self.server.hits += 1
        self.send_response(self.server.status)
        self.end_headers()
        self.wfile.write(f"{self.server.key}:\n  - {self.server.domain}\n".encode())

    def log_message(self, *_):
        pass


def route(domain=DOMAIN):
    # Both the downloaded list and the fallback yield a successful connection.
    # Only the relay which actually delivered the token distinguishes them.
    with connect(run.mixed) as sock:
        assert run.handshake(sock, run.target, domain)
        token = os.urandom(16)
        sock.sendall(token)
        assert read(sock, 16) == token
        return run.lab.receipts[token]


def rule_case(server, case, native):
    server.hits = 0
    server.key = "rules" if case == "T14" else "payload"
    server.status = 503 if case.startswith("503") else 200
    server.domain = DOMAIN
    base = f"http://{HOST}:{server.server_port}"
    origin = base + "/source"
    if case == "T11":
        origin = None
    if case in ("T12", "T15"):
        origin = "https://example.org/source"
    provider = dict(type="http", behavior="domain", url=base + "/rules")
    if case == "T13":
        provider["proxy"] = "DIRECT"
    if case in ("T15", "503-backup"):
        provider["payload"] = [ALTERNATE]
    if case == "T16":
        provider["interval"] = 1
    # For explicit DIRECT, ordinary routing must not accidentally satisfy the case.
    default = "REJECT" if case == "T13" else "DIRECT"
    source = {"proxies": [node("A"), node("B")], "rule-providers": {"Sites": provider},
              "rules": [f"DST-PORT,{server.server_port},{default}", "RULE-SET,Sites,A", "MATCH,B"]}
    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        if native:
            process = reference(root, source)
        else:
            data = compile_source(root, source, origin)
            if data.startswith(b"stage:"):
                return data.strip().decode(), server.hits
            assert report(root, data)["valid"] and server.hits == 0
            if case == "503":
                with run.core(data, failure="rule_provider:0:503"):
                    return "rule_provider:0:503", server.hits
            process = run.core(data)
        with process:
            # AB = downloaded, BA = alternate, BB = neither.
            path = route() + route(ALTERNATE)
            if case == "T16":
                assert path == "AB" and server.hits >= 1
                count = server.hits
                server.domain = ALTERNATE
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    if server.hits > count and route() + route(ALTERNATE) == "BA":
                        return "AB->BA", server.hits
                    time.sleep(.1)
                return "AB->" + route() + route(ALTERNATE), server.hits
            return path, server.hits


def rule_result(server, case, native):
    path, hits = rule_case(server, case, native)
    if case != "T16":
        return path, hits
    # A busy host can observe more than one periodic request.
    print("     T16", "native" if native else "core", path, "requests", hits)
    return path, "2+" if hits >= 2 else hits


def rule_events():
    return [(e["code"], e["message"]) for e in run.api("/wayline/events")["events"]
            if e["code"].startswith("rule_")]


def classical_rows():
    primary = "DOMAIN,example.org"
    other = "DOMAIN,other.example.org"
    invalid = "DOMAIN-REGEX,[bad"
    mixed = [primary, "NETWORK,icmp"]
    bad_process = "PROCESS-NAME-REGEX,[bad"
    bad_group = "AND,((NETWORK,icmp),(PROCESS-NAME,Example))"
    # The editor rejects NETWORK,icmp in declarations. Exercise native rejection
    # after the valid process child using an invalid regex in the backup.
    bad_backup_group = "AND,((PROCESS-NAME,Example),(DOMAIN-REGEX,[bad))"
    process = "PROCESS-NAME-REGEX,^Example$"
    group = "AND,((NETWORK,TCP),(PROCESS-NAME,Example))"
    cases = [
        ("mixed", mixed, [], "AB"),
        ("mixed with backup", mixed, [other], "AB"),
        ("invalid YAML", None, [], "BB"),
        ("invalid YAML with backup", None, [other], "BA"),
        ("partial backup", [primary], [other, invalid], "AB"),
        ("503 partial backup", [], [other, invalid], "BA"),
        ("503 unusable backup", [], [invalid], "BB"),
        ("ignored process", [primary, bad_process], [], "AB"),
        ("ignored process with backup", [primary, bad_process], [other], "AB"),
        ("ignored backup process", [primary], [other, bad_process], "AB"),
        ("503 ignored backup process", [], [other, bad_process], "BA"),
        ("ignored group", [primary, bad_group], [other], "AB"),
        ("503 ignored backup group", [], [other, bad_backup_group], "BA"),
    ]
    for label, row in [("unreachable GEOIP", "AND,((NETWORK,icmp),(GEOIP,CN))"),
                       ("unreachable GEOSITE", "OR,((DOMAIN-REGEX,[bad),(GEOSITE,example))")]:
        cases.extend([(label, [primary, row], [], "AB"),
                      (label + " with backup", [primary, row], [other], "AB")])
    # This malformed regex is importable in the backup declaration.
    skipped = "OR,((DOMAIN-REGEX,[bad),(GEOSITE,example))"
    cases.extend([("skipped backup geo", [primary], [other, skipped], "AB"),
                  ("503 skipped backup geo", [], [other, skipped], "BA")])
    for keyword in ("geosite:foo", "process-name,foo"):
        regex = f"DOMAIN-REGEX,^({keyword}|example)[.]org$"
        cases.extend([(keyword, [regex], [other], "AB"),
                      ("503 " + keyword, [], [regex], "AB")])

    cases.extend([
        ("retained process", [primary, process], [], "AB"),
        ("retained group", [primary, group], [], "AB"),
        ("retained backup process", [primary], [other, process], "AB"),
        ("retained backup group", [primary], [other, group], "AB"),
        ("partial missing database", [primary, "GEOIP,CN"], [other], "AB"),
        ("missing backup geo", [primary], [other, "GEOSITE,example"], "AB"),
    ])

    class Resource(BaseHTTPRequestHandler):
        def do_GET(self):
            assert self.path == "/rules"
            self.server.hits += 1
            self.send_response(self.server.status)
            self.end_headers()
            self.wfile.write(self.server.body)

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer((HOST, 0), Resource) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for label, rows, backup, expected in cases:
                server.status = 503 if rows == [] else 200
                server.body = b"broken" if rows is None else (
                    "payload:\n" + "".join(f"  - '{row}'\n" for row in rows)).encode()
                provider = dict(type="http", behavior="classical", proxy="DIRECT",
                                url=f"http://{HOST}:{server.server_port}/rules")
                if backup:
                    provider["payload"] = backup
                source = {"proxies": [node("A"), node("B")], "find-process-mode": "off",
                          "rule-providers": {"Sites": provider},
                          "rules": ["RULE-SET,Sites,A", "MATCH,B"]}
                for native in (True, False):
                    server.hits = 0
                    with TemporaryDirectory(dir=work) as tmp:
                        root = Path(tmp)
                        failure = False
                        if native:
                            process = reference(root, source)
                        else:
                            data = compile_source(root, source)
                            assert report(root, data)["valid"] and server.hits == 0, label
                            if expected == "BB":
                                failure = "rule_provider:0:503" if server.status == 503 else "rule_provider:0:content"
                            process = run.core(data, failure=failure)
                        with process:
                            if not failure:
                                path = route("example.org") + route("other.example.org")
                                assert path == expected, (label, native, path)
                                if not native and ("unreachable" in label or "backup geo" in label):
                                    event = "rule_fallback" if server.status == 503 else "rule_http"
                                    detail = "0:503" if server.status == 503 else "0:1"
                                    assert (event, detail) in rule_events()
                        if not native and label.startswith("unreachable"):
                            with run.core(data):
                                assert route("example.org") + route("other.example.org") == expected
                                assert ("rule_cache", "0:1") in rule_events()
                        assert server.hits == 1, (label, native, server.hits)
                print("PASS classical", label, "native", expected, 1, "core", failure or expected, server.hits)
        finally:
            server.shutdown()
            thread.join()


def routing_rules():
    proxies = [node("A"), dict(node("B"), udp=True)]
    for label, predicate in [
        ("geo literal", "DOMAIN-REGEX,^(geosite:foo|app)[.]invalid$"),
        ("process literal", "DOMAIN-REGEX,^(process-name,foo|app)[.]invalid$"),
        ("LAN", "SRC-GEOIP,LaN"),
        ("inbound", "IN-TYPE,HTTP / SOCKS"),
        ("control", "NETWORK,TCP"),
    ]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            source = {"proxies": proxies, "find-process-mode": "off",
                      "rules": ["SUB-RULE,(NETWORK,TCP),Nested", "MATCH,B"],
                      "sub-rules": {"Nested": [f"AND,(({predicate}),(DOMAIN,{DOMAIN})),A", "MATCH,B"]}}
            with reference(root, source):
                assert route() + route(ALTERNATE) == "AB"
            data = compile_source(root, source)
            assert report(root, data)["valid"]
            with run.core(data):
                assert route() + route(ALTERNATE) == "AB"
            print("PASS routing", label, "AB")


def routing_policy():
    for predicate, expected in [
        ("PROCESS-NAME,Example", "B"),
        ("NOT,((PROCESS-PATH,/example))", "A"),
        ("OR,((PROCESS-NAME,Example),(PROCESS-NAME-REGEX,^$))", "A"),
        ("PROCESS-PATH-REGEX,^$", "A"),
        ("REMATCH-NAME,Example", "B"),
    ]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            source = {"proxies": [node("A"), node("B")], "find-process-mode": "off",
                      "rules": [f"AND,((NETWORK,TCP),({predicate})),A", "MATCH,B"]}
            with reference(root, source):
                assert route() == expected
            data = compile_source(root, source)
            if predicate.startswith("REMATCH-"):
                assert data.strip() == b"compile:unsafe_rule"
                continue
            with run.core(data):
                assert route() == expected
            print("PASS routing lookup off", predicate, expected)

    # The generated other-traffic entry must skip the next personal rule.
    with TemporaryDirectory(dir=work) as tmp:
        root = Path(tmp)
        proxies = [node("A"), node("B")]
        tail = [f"DOMAIN,{DOMAIN},A", "MATCH,DIRECT"]
        head = [f"DOMAIN,{DOMAIN},wl_follow_0", "NETWORK,TCP,B"]
        rematch = {"name": "wl_follow_0", "type": "rematch", "target-sub-rule": "wl_other",
                   "target-rematch-name": "wl_follow_0"}
        with reference(root, {"proxies": proxies + [rematch], "rules": head + tail, "sub-rules": {"wl_other": tail}}):
            assert route() == "A"
        source = {"mode": "rule", "mixed-port": run.mixed, "proxies": proxies,
                  "wayline-other-traffic": len(head), "rules": head + tail}
        assert report(root, encoded(source))["valid"]
        with run.core(encoded(source)):
            assert route() == "A"
        print("PASS other traffic rematch A")


def udp_guards():
    def packet(path):
        with bind(socket.SOCK_DGRAM) as client, connect(run.mixed) as control:
            relay = run.handshake(control, port(client), cmd=3)[1]
            run.send_packet(client, relay, run.target, path is not None, path)

    for label, rules, native, subscription, local in [
        ("ordinary", ["NETWORK,UDP,A", "MATCH,B"], "B", "B", None),
        ("sub-rule", ["SUB-RULE,(NETWORK,UDP),Nested", "MATCH,B"], "B", "B", "subrule_udp"),
        ("final", ["MATCH,A"], "", None, None),
        ("supported", ["MATCH,B"], "B", "B", "B"),
    ]:
        source = {"proxies": [node("A"), dict(node("B"), udp=True)], "rules": rules}
        if label == "sub-rule":
            source["sub-rules"] = {"Nested": ["MATCH,A"]}
        for origin, expected in [("https://example.org/source", subscription), (None, local)]:
            with TemporaryDirectory(dir=work) as tmp:
                root = Path(tmp)
                with reference(root, source):
                    packet(native)
                data = compile_source(root, source, origin)
                if expected == "subrule_udp":
                    assert data.strip() == b"compile:subrule_udp"
                    continue
                assert report(root, data)["valid"]
                with run.core(data):
                    packet(expected)
        print("PASS UDP", label, "native/subscription/local", (native, subscription, local))


def routing_errors():
    for section in ("rules", "sub-rules", "rule-providers"):
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            rows = ["DOMAIN,other.example.org", "DOMAIN-REGEX,[bad"]
            source = {"proxies": [node("A"), node("B")], "rules": ["MATCH,B"]}
            expected = {"code": "invalid_rule", "section": section, "index": 1}
            if section == "rules":
                source["rules"][:0] = [row + ",A" for row in rows]
            elif section == "sub-rules":
                source["rules"].insert(0, "SUB-RULE,(NETWORK,TCP),Nested")
                source[section] = {"Nested": [row + ",A" for row in rows]}
                expected["group"] = 0
            else:
                source["rules"].insert(0, "RULE-SET,Sites,A")
                source[section] = {"Sites": dict(type="inline", behavior="classical", payload=rows)}
                expected.update(code="provider_content", group=0)
            prefix = "rules[1] [" if section == "rules" else "sub-rules[Nested][1] ["
            valid = subprocess.check_output(sandbox("native", "check", prefix, policy=OFFLINE),
                                            input=encoded(source), cwd=root, env=env(root), timeout=10).strip()
            assert valid == (b"valid" if section == "rule-providers" else b"invalid")
            data = compile_source(root, source)
            result = subprocess.run(sandbox("core", "check", policy=OFFLINE), input=data, cwd=root,
                                    env=env(root), stdout=subprocess.PIPE, timeout=10)
            assert result.returncode == 1 and json.loads(result.stdout)["diagnostics"] == [expected], result.stdout
            print("PASS routing error", section, valid, expected)


def rule_ranges():
    for predicate in ["DST-PORT,[1-65535]", "DST-PORT,[1-2]/\t[3-65535]",
                      "DST-PORT,1-2/\t3-65535", "DSCP,[0]/\t[1-63]"]:
        condition = f"AND,(({predicate}),(DOMAIN,{DOMAIN}))"
        for inline in (False, True):
            with TemporaryDirectory(dir=work) as tmp:
                root = Path(tmp)
                source = {"proxies": [node("A"), node("B")], "rules": [condition + ",A", "MATCH,B"]}
                if inline:
                    source["rules"][0] = "RULE-SET,Sites,A"
                    source["rule-providers"] = {"Sites": dict(type="inline", behavior="classical", payload=[condition])}
                with reference(root, source):
                    assert route() + route(ALTERNATE) == "AB"
                data = compile_source(root, source)
                assert report(root, data)["valid"]
                with run.core(data):
                    assert route() + route(ALTERNATE) == "AB"
                print("PASS range", repr(predicate), "inline" if inline else "routing", "AB")

    for predicate in ["DST-PORT,1-\t2", "DSCP,[0]/[1-\t63]", "IN-PORT,[\t1-2]"]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            data = encoded({"mode": "rule", "rules": [predicate + ",REJECT", "MATCH,DIRECT"]})
            assert subprocess.check_output(sandbox("native", "check", policy=OFFLINE),
                                           input=data, cwd=root, env=env(root), timeout=10).strip() == b"invalid"
            assert report(root, data) == "invalid_rule/rules"
            print("PASS invalid endpoint", repr(predicate))


def rule_files():
    for behavior, fmt, row in [
        ("domain", "text", DOMAIN), ("domain", "mrs", DOMAIN),
        ("ipcidr", "mrs", "127.0.0.1/32"), ("ipcidr", "text", "127.0.0.1/32"),
        ("classical", "text", "DOMAIN," + DOMAIN),
        ("classical", "yaml", "DOMAIN," + DOMAIN),
    ]:
        with TemporaryDirectory(dir=work) as tmp:
            root = Path(tmp)
            body = (row + "\n").encode()
            if fmt == "mrs":
                body = subprocess.check_output(sandbox("native", "mrs", behavior, policy=OFFLINE),
                                               input=body, cwd=root, env=env(root))
            elif fmt == "yaml":
                body = b"rules:\n  - " + body
            write_pool(root, body)
            rule = "RULE-SET,Sites,A"
            if behavior == "ipcidr":
                rules = [f"DOMAIN,{ALTERNATE},B", rule + ",src", "MATCH,B"]
            else:
                rules = ["SUB-RULE,(NETWORK,TCP),Nested", "MATCH,B"]
            source = {"proxies": [node("A"), node("B")], "rules": rules,
                      "rule-providers": {"Sites": dict(type="file", format=fmt, behavior=behavior, path="pool.yaml")}}
            if behavior != "ipcidr":
                source["sub-rules"] = {"Nested": ["AND,((NETWORK,TCP),(RULE-SET,Sites)),A", "MATCH,B"]}
            with reference(root, source):
                assert route() + route(ALTERNATE) == "AB"
            data = compile_source(root, source, None if behavior == "ipcidr" else "https://example.org/source")
            path = root / OWNER / "Providers" / "pool.yaml"
            path.unlink()
            assert report(root, data)["valid"]
            path.write_bytes(body)
            with run.core(data):
                assert route() + route(ALTERNATE) == "AB"
            if (behavior, fmt) == ("classical", "text"):
                source.pop("sub-rules")
                source["rules"] = [rule, "MATCH,B"]
                source["rule-providers"]["Sites"]["payload"] = [row]
                with TemporaryDirectory(dir=work) as other:
                    local = Path(other)
                    local_data = compile_source(local, source, None)
                    for content in (b"", b"GEOIP,CN\n"):
                        write_pool(local, content)
                        with reference(local, source):
                            assert route() == "B"
                        with run.core(local_data):
                            assert route() == "B" and ("rule_file", "0:0") in rule_events()
                print("PASS empty text and missing database file supersede backup A")
            path.unlink()
            path.symlink_to(root / "pool.yaml")
            with run.core(data, failure="rule_provider:0:0"):
                pass
            print("PASS rule file", behavior, fmt, "AB, symlink rejected")


def rule_lifecycle():
    first = f"payload:\n  - DOMAIN,{DOMAIN}\n".encode()
    second = f"rules:\n  - DOMAIN,{ALTERNATE}\n".encode()
    hits = []
    closed = Event()

    class Feed(BaseHTTPRequestHandler):
        def do_GET(self):
            via = run.lab.paths.get(("tcp", self.client_address[1]), "DIRECT")
            hits.append((self.path, via, self.headers["If-None-Match"]))
            status, body = self.server.reply
            if self.path == "/jump":
                self.send_response(302)
                self.send_header("Location", "/rules")
                self.end_headers()
                return
            if status == 0:
                self.connection.settimeout(28)
                if self.connection.recv(1) == b"":
                    closed.set()
                return
            if status == -1:
                self.send_response(200)
                self.send_header("Content-Length", str(len(body) + 8))
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_response(status)
            if status == 200:
                self.send_header("ETag", '"sample"')
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    def expect(code, value, path):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if rule_events()[-1:] == [(code, f"0:{value}")]:
                assert route() + route(ALTERNATE) == path, (code, value, path)
                return
            time.sleep(.04)
        raise AssertionError((code, value, rule_events(), hits))

    with ThreadingHTTPServer((HOST, 0), Feed) as server, TemporaryDirectory(dir=work) as tmp:
        Thread(target=server.serve_forever, daemon=True).start()
        root = Path(tmp)
        base = f"http://{HOST}:{server.server_port}"
        provider = dict(type="http", behavior="classical", proxy="B", url=base + "/jump",
                        interval=0, payload=["DOMAIN," + ALTERNATE])
        source = {"proxies": [node("A"), node("B")], "find-process-mode": "off",
                  "rule-providers": {"Sites": provider},
                  "rules": [f"DST-PORT,{server.server_port},REJECT", "RULE-SET,Sites,A", "MATCH,B"]}
        run.lab.feed = server.server_port
        try:
            server.reply = 200, first
            with TemporaryDirectory(dir=work) as other, reference(Path(other), source):
                assert route() + route(ALTERNATE) == "AB"
            redirect = [("/jump", "B", None), ("/rules", "B", None)]
            assert hits == redirect, hits
            hits.clear()
            data = compile_source(root, source)
            assert report(root, data)["valid"] and not hits
            with run.core(data):
                expect("rule_http", 1, "AB")
                run.reload(data.decode(), 409)
                assert hits == redirect
            cache, = (root / OWNER / "ProviderCache").iterdir()
            assert cache.read_bytes() == first and cache.stat().st_uid == os.getuid()
            assert cache.stat().st_mode & 0o777 == 0o600
            hits.clear()
            server.reply = 503, b""
            os.utime(cache, (1, 1))
            with run.core(data):
                expect("rule_cache", 1, "AB")
                time.sleep(1.2)
                assert not hits
            cache.write_bytes(b"broken")
            with run.core(data):
                expect("rule_fallback", 503, "BA")
                assert hits == redirect
            print("PASS rule redirect via B, zero interval offline cache, damaged cache and fallback")

            # A body with no bytes is still an accepted zero-count strategy.
            # Reopening the same cache must not silently switch to fallback.
            for native in (True, False):
                with TemporaryDirectory(dir=work) as other:
                    empty = Path(other)
                    hits.clear()
                    server.reply = 204, b""
                    if not native:
                        compiled = compile_source(empty, source)
                    for cold in (True, False):
                        with (reference(empty, source) if native else run.core(compiled)):
                            if native:
                                assert route() + route(ALTERNATE) == "BB"
                            else:
                                expect("rule_http" if cold else "rule_cache", 0, "BB")
                            assert hits == redirect, hits
                        server.reply = 503, b""
            print("PASS zero-byte HTTP 204 replaces backup, zero requests on restart")

            # A successful empty strategy replaces a usable backup, even
            # when this makes the loopback target reachable directly.
            for native in (True, False):
                with TemporaryDirectory(dir=work) as other:
                    home = Path(other)
                    hits.clear()
                    test = dict(source, rules=["RULE-SET,Sites,A", "MATCH,DIRECT"])
                    test["rule-providers"] = {"Sites": dict(provider, proxy="DIRECT", url=base + "/rules",
                                                            payload=["NETWORK,TCP"])}
                    if not native:
                        compiled = compile_source(home, test)
                    server.reply = 503, b""
                    with (reference(home, test) if native else run.core(compiled)):
                        assert route(HOST) == "A" and len(hits) == 1
                    hits.clear()
                    server.reply = 200, b"payload:\n  - GEOIP,CN\n"
                    with (reference(home, test) if native else run.core(compiled)):
                        before = len(run.lab.attempts)
                        assert route(HOST) == "" and len(run.lab.attempts) == before
                        assert len(hits) == 1
                        if not native:
                            assert ("rule_http", "0:0") in rule_events()
            print("PASS missing database supersedes A, target received DIRECT without proxy")

            # Check the intermediate publication before allowing a clean update
            # that would otherwise hide a rejected second response.
            provider.update(url=base + "/rules", proxy="DIRECT", interval=1)
            mixed = second + b"  - AND,((NETWORK,icmp),(GEOIP,CN))\n"
            for native in (True, False):
                with TemporaryDirectory(dir=work) as other:
                    home = Path(other)
                    hits.clear()
                    server.reply = 200, first
                    if native:
                        process = reference(home, source)
                    else:
                        data = compile_source(home, source)
                        assert report(home, data)["valid"] and not hits
                        process = run.core(data)
                    with process:
                        for count, (body, expected) in enumerate([(first, "AB"), (mixed, "BA"), (second, "BA")], 1):
                            server.reply = 200, body
                            deadline = time.monotonic() + 5
                            while time.monotonic() < deadline:
                                if len(hits) == count and (native or len(rule_events()) >= count):
                                    if route() + route(ALTERNATE) == expected:
                                        break
                                time.sleep(.04)
                            else:
                                raise AssertionError((native, count, hits))
                            assert len(hits) == count and hits[-1][:2] == ("/rules", "DIRECT")
                            if not native:
                                assert rule_events()[-1] == ("rule_http", "0:1"), rule_events()
                                cache, = (home / OWNER / "ProviderCache").iterdir()
                                assert cache.read_bytes() == body
                    print("PASS skipped geo update", "native" if native else "core", "AB->BA->BA", len(hits))

            root = Path(tmp) / "updates"
            root.mkdir()
            data = compile_source(root, source)
            hits.clear()
            server.reply = 200, first
            with run.core(data):
                expect("rule_http", 1, "AB")
                fresh, = (root / OWNER / "ProviderCache").iterdir()
                server.reply = -1, second
                expect("rule_failed", 0, "AB")
                assert fresh.read_bytes() == first
                server.reply = 200, b"broken"
                expect("rule_failed", "content", "AB")
                assert fresh.read_bytes() == first
                server.reply = 200, b"payload:\n  - PROCESS-NAME,Example\n"
                expect("rule_http", 1, "BB")
                missing = b"payload:\n  - GEOIP,CN,no-resolve\n"
                server.reply = 200, missing
                expect("rule_http", 0, "BB")
                assert fresh.read_bytes() == missing and len(hits) == 5
            # Reopen the same response without another GET. The synthetic
            # database maps 127.0.0.1 to CN. The fallback matches only ALTERNATE.
            provider["interval"] = 0
            # The fixture registers the same synthetic source on each compilation.
            (root / OWNER / "source.json").unlink()
            cached = compile_source(root, source)
            with run.core(cached):
                expect("rule_cache", 0, "BB")
            db = root / "synthetic.metadb"
            subprocess.run(sandbox("tests", "-test.run=^TestCountry$", policy=OFFLINE),
                           cwd=root, env=dict(env(root), WAYLINE_SYNTHETIC_DB=str(db),
                                              GORACE="atexit_sleep_ms=0"), check=True)
            with run.core(cached, country=db.read_bytes()):
                assert ("rule_cache", "0:1") in rule_events() and route(HOST) == "A"
            assert len(hits) == 5
            provider["interval"] = 1
            os.utime(fresh)
            server.reply = 200, first
            with run.core(data):
                expect("rule_http", 1, "AB")
                server.reply = 200, second
                deadline = time.monotonic() + 4
                while len(rule_events()) < 3 and time.monotonic() < deadline:
                    time.sleep(.04)
                expect("rule_http", 1, "BA")
                assert len(hits) == 7 and fresh.read_bytes() == second, hits
                assert all(h[:2] == ("/rules", "DIRECT") for h in hits)
                server.reply = 0, b""
                deadline = time.monotonic() + 4
                while len(hits) < 8 and time.monotonic() < deadline:
                    time.sleep(.03)
                assert len(hits) == 8 and hits[-1][2] == '"sample"', hits
            assert closed.wait(3) and fresh.read_bytes() == second
            time.sleep(1.2)
            assert len(hits) == 8
            print("PASS interrupted and malformed updates retained AB, process BB, missing DB BB, cached zero, restored DB A, AB to BA, in-flight request closed", len(hits))

            os.utime(fresh, (1, 1))
            hits.clear()
            server.reply = 503, b""
            with run.core(data):
                expect("rule_failed", 503, "BA")
                assert rule_events()[0] == ("rule_cache", "0:1")
                # Native force refresh plus the already-due timer.
                deadline = time.monotonic() + 3
                while len(rule_events()) < 3 and time.monotonic() < deadline:
                    time.sleep(.03)
                assert len(hits) == 2 and fresh.read_bytes() == second, hits
                server.reply = 200, first
                expect("rule_http", 1, "AB")
                assert len(hits) == 3
            print("PASS expired rule cache BA, two failed native requests, third restored AB")

            root = Path(tmp) / "timeout"
            root.mkdir()
            provider.update(url=base + "/timeout", interval=0)
            del provider["payload"]
            data = compile_source(root, source)
            for native in (True, False):
                hits.clear()
                closed.clear()
                server.reply = 0, b""
                start = time.monotonic()
                process = reference(root, source, timeout=30) if native else run.core(
                    data, failure="rule_provider:0:timeout", timeout=30)
                with process:
                    if native:
                        assert route() + route(ALTERNATE) == "BB"
                    assert closed.wait(2) and hits == [("/timeout", "DIRECT", None)], hits
                    elapsed = time.monotonic() - start
                    assert 19 < elapsed < 30, elapsed
                    print("PASS rule timeout", "native BB" if native else "core failed", round(elapsed, 1))
            # Revoke a startup with a pending HTTP request, before ready.
            hits.clear()
            closed.clear()
            server.reply = 0, b""
            with TemporaryDirectory(dir=work) as other:
                with subprocess.Popen(sandbox("core", "run"), cwd=other, env=env(other),
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                    child.stdin.write(len(data).to_bytes(4, "big") + data)
                    child.stdin.flush()
                    deadline = time.monotonic() + 5
                    while not hits and time.monotonic() < deadline:
                        time.sleep(.03)
                    child.stdin.close()
                    assert hits == [("/timeout", "DIRECT", None)]
                    assert closed.wait(3)
                    run.check_failed_exit(child, 3)
                    assert json.loads(child.stdout.readline())["event"] == "failed"
                    assert not list((root / OWNER / "ProviderCache").iterdir())
            print("PASS revoked startup closes pending rule request before ready")
        finally:
            run.lab.feed = None
            server.shutdown()


def shared_rule_url():
    hits = []
    class Feed(BaseHTTPRequestHandler):
        def do_GET(self):
            via = run.lab.paths.get(("tcp", self.client_address[1]), "DIRECT")
            role = self.headers["X-Role"]
            hits.append((role, via, self.headers["If-None-Match"]))
            self.send_response(200)
            self.send_header("ETag", '"' + role + '"')
            self.end_headers()
            if role == "pool":
                self.wfile.write(encoded({"proxies": [dict(node("B"), name="Relay")]}))
            else:
                self.wfile.write(f"payload:\n  - {DOMAIN}\n".encode())

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer((HOST, 0), Feed) as server, TemporaryDirectory(dir=work) as tmp:
        run.lab.feed = server.server_port
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            url = f"http://{HOST}:{server.server_port}/both"
            source = pool()
            source["proxies"] = [node("A"), node("B")]
            source["proxy-providers"]["Pool"] = dict(type="http", proxy="DIRECT", url=url,
                                                      header={"X-Role": ["pool"]})
            source["rule-providers"] = {"Sites": dict(type="http", proxy="Pick", behavior="domain",
                url=url, header={"X-Role": ["rules"]}, interval=1, payload=[ALTERNATE])}
            source["rules"] = [f"DST-PORT,{server.server_port},REJECT", "RULE-SET,Sites,A", "MATCH,B"]
            root = Path(tmp)
            data = compile_source(root, source)
            assert report(root, data)["valid"] and not hits
            with run.core(data):
                assert route() + route(ALTERNATE) == "AB"
                deadline = time.monotonic() + 4
                while len(hits) < 3 and time.monotonic() < deadline:
                    time.sleep(.05)
                assert hits[0] == ("pool", "DIRECT", None) and len(hits) >= 3
                assert all(hit == ("rules", "B", None) for hit in hits[1:]), hits
            files = list((root / OWNER / "ProviderCache").iterdir())
            assert len(files) == 2 and all((f.stat().st_mode & 0o777) == 0o600 for f in files)
            assert all(b"etag" not in subprocess.check_output(["/usr/bin/xattr", f]) for f in files)
            assert sum(b"payload:" in f.read_bytes() for f in files) == 1
            source["rule-providers"]["Sites"]["proxy"] = "Dead"
            source["proxies"].append(dict(node("Dead"), port=run.lab.dead))
            source["rule-providers"]["Sites"]["header"] = {"X-Role": ["unavailable"]}
            hits.clear()
            attempts = len(run.lab.attempts)
            with TemporaryDirectory(dir=work) as other, run.core(compile_source(Path(other), source)):
                assert route() + route(ALTERNATE) == "BA" and hits == [("pool", "DIRECT", None)], hits
                assert any(a[0] == "dead" for a in run.lab.attempts[attempts:])
            print("PASS shared URL, rule download via loaded pool B, failed exit uses fallback")
        finally:
            run.lab.feed = None
            server.shutdown()


def rule_sets():
    with ThreadingHTTPServer((HOST, 0), Rules) as server:
        run.lab.feed = server.server_port
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with TemporaryDirectory(dir=work) as tmp:
                server.hits, server.status, server.key, server.domain = 0, 503, "payload", DOMAIN
                base = f"http://{HOST}:{server.server_port}"
                source = pool()
                source["proxy-providers"]["Pool"] = dict(type="http", url=base + "/rules")
                source["proxies"] = [node("A")]
                source["rules"] = ["MATCH,A"]
                with run.core(compile_source(Path(tmp), source, base + "/source")):
                    group, = run.api("/wayline/groups").values()
                    assert server.hits > 0 and group["Failed"] and not group["Members"]
                    record("T09/503", route(), "A")
            run.lab.feed = None
            for case in ["same", "T11", "T12", "T13", "T14", "T15", "503-backup", "503", "T16"]:
                reference_result = rule_result(server, case, True)
                expected = {"503": ("BB", 1), "503-backup": ("BA", 1)}.get(case, ("AB", 1))
                if case == "T16":
                    expected = ("AB->BA", "2+")
                assert reference_result == expected, (case, "native", reference_result)
                # No downloaded rules or fallback. Wayline currently surfaces the error.
                if case == "503":
                    expected = ("rule_provider:0:503", 1)
                actual = rule_result(server, case, False)
                record(case if case in TESTS else "control/" + case, actual, expected)
        finally:
            server.shutdown()
            thread.join()


def contracts():
    for case, tests in [
        ("T17", ["TestDelayUsesIndependentHealth", "TestServiceProviderHealthIsolation"]),
        ("T18", ["TestProviderFileRefresh", "TestProviderAmbiguousChoice", "TestServiceProviderSelectedExit"]),
        ("T19", ["TestDNSSubscriptionNode", "TestServiceProviderClientHello"]),
        ("T20", ["TestServiceSelectionCancel", "TestServiceSelectionBackoff", "TestServiceSelectionLazySelector",
                 "TestTrafficTrackerDelivery", "TestTrafficForcedClose"]),
    ]:
        for name in tests:
            with TemporaryDirectory(dir=work) as tmp:
                output = subprocess.check_output(sandbox("tests", "-test.v", f"-test.run=^{name}$",
                    "-test.timeout=45s"), cwd=tmp, env=dict(env(tmp), GORACE="atexit_sleep_ms=0"),
                    timeout=50, text=True)
                assert f"--- PASS: {name} " in output and "--- SKIP:" not in output, name
        observed.add(case + "/go")
        print("PASS", case, *tests)


if __name__ == "__main__":
    if not __debug__ or os.geteuid() == 0:
        raise RuntimeError("run unprivileged, without -O")
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("build", type=Path)
    parser.add_argument("--require", nargs="+", choices=sorted(TESTS), default=[],
                        help="declare required coverage (the full matrix always runs)")
    args = parser.parse_args()
    work = args.build.resolve(strict=True)
    run.binary = work / "core"
    with Lab() as run.lab:
        run.target = run.lab.target
        with bind() as listener:
            run.mixed = port(listener)
            with bind(socket.SOCK_DGRAM, run.mixed):
                pass
        check_options()
        collections()
        selections()
        node_dns()
        download_checks()
        download_routes()
        rule_sets()
        classical_rows()
        routing_errors()
        routing_rules()
        rule_ranges()
        routing_policy()
        udp_guards()
        rule_files()
        shared_rule_url()
        rule_lifecycle()
        # T18 also covers live updates with a namesake, removal and explicit repair.
        observed.add(run.external_provider(run.binary, work / "fixture"))
    contracts()
    check_coverage(args.require)
    print(f"{len(MATRIX)} cases passed")
    print("Additional HTTP checks: PASS")
