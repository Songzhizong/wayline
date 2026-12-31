"""Real WaylineCore loopback acceptance. No service can dial arbitrary targets."""
import argparse
import base64
import ctypes
from http.client import HTTPConnection
import json
import os
import secrets
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from threading import Event

from loopback import Lab, HOST, DOMAIN, bind, port, read, destination, address, connect

race_check = False

# macOS 15's localhost filter rejects ::ffff:127.0.0.1. Go 1.27 treats
# EPERM during its mapped-address bind probe as dual-stack support, then
# sends IPv4 UDP through a socket the sandbox won't let reach the target.
# Report unavailable addresses for denied binds only. Keep all allowlists.
SANDBOX = """(version 1)(allow default)(deny network*)
(deny network-bind (with errno EADDRNOTAVAIL))
(allow network-bind (local ip "localhost:*") (local unix-socket))
(allow network-inbound (local ip "localhost:*") (local unix-socket))
(allow network-outbound (remote ip "localhost:*") (remote unix-socket))"""


# Darwin 27 restricts sandbox errno values. Keep the loopback-only policy
# and return a supported denial code for all other bind attempts.
if int(os.uname().release.split('.')[0]) >= 27:
    SANDBOX = SANDBOX.replace('errno EADDRNOTAVAIL', 'errno EACCES')


def handshake(sock, number, host=HOST, cmd=1, password=None):
    method = 2 if password else 0
    sock.sendall(bytes([5, 1, method]))
    if read(sock, 2) != bytes([5, method]):
        return None
    if password:
        sock.sendall(b'\1\4test' + bytes([len(password)]) + password)
        if read(sock, 2) != b'\1\0':
            return None
    sock.sendall(bytes([5, cmd, 0]) + address(host, number))
    assert read(sock, 3) == b'\5\0\0'
    return destination(sock)


def send_packet(sock, relay, target, expect, path=""):
    data = secrets.token_bytes(16)
    frame = bytes(3) + address(HOST, target) + data
    sock.sendto(frame, (HOST, relay))
    sock.settimeout(2 if expect else 0.5)
    try:
        reply = sock.recv(4096)
    except TimeoutError:
        reply = None
    assert (reply == frame if expect else reply is None), (
        'unexpected UDP reply', 'expected', expect, 'delivered', data in lab.receipts,
        'received', reply is not None)
    assert lab.receipts.get(data) == (path if expect else None), ('unexpected UDP delivery', expect)


def api(path, method='GET', body=None, status=200):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(5)
        s.connect(str(uds))
        client = HTTPConnection('localhost', timeout=5)
        client.sock = s
        try:
            client.request(method, path, json.dumps(body) if body else None,
                           {'Content-Type': 'application/json'})
            response = client.getresponse()
            result = response.read()
            assert response.status == status, (path, status, response.status)
            return json.loads(result) if result else None
        finally:
            client.close()


def config(*rules, auth=False):
    result = {'mode': 'rule', 'allow-lan': False, 'bind-address': HOST,
              'port': http, 'socks-port': socks, 'mixed-port': mixed,
              'tun': {'enable': False}, 'profile': {'store-selected': False, 'store-fake-ip': False},
              'rules': list(rules) + ['MATCH,DIRECT']}
    if auth:
        result['authentication'] = ['test:dummy']
    return result


class StartupFailure(AssertionError):
    """A reported startup error, distinct from a broken test or an unexpected exit."""


def check_failed_exit(proc, timeout):
    # main.go writes a failed event and exits 1. A later crash is not that failure.
    status = proc.wait(timeout=timeout)
    assert status == 1, ('unexpected failed startup exit', status)


@contextmanager
def core(payload, failure=False, program=None, command="run", links=None, timeout=12, *, expected_exit=0, country=None, failure_evidence=None):
    global uds
    with tempfile.TemporaryDirectory(dir='/tmp') as work:
        uds = Path(work) / 'core.sock'
        env = {'HOME': work, 'TMPDIR': work, 'PATH': '/usr/bin:/bin'}
        if country is not None:
            from hashlib import sha256
            (Path(work) / "country.snapshot").write_bytes(country)
            env["WAYLINE_COUNTRY_SHA256"] = sha256(country).hexdigest()
        if links:
            env['WAYLINE_DNS_DIR'] = links
        if race_check:
            env['GORACE'] = 'log_path=./race-report atexit_sleep_ms=50'
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        with subprocess.Popen(['/usr/bin/sandbox-exec', '-p', SANDBOX, program or binary, command],
                              cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as proc:
            try:
                proc.stdin.write(struct.pack('!I', len(data)) + data)
                proc.stdin.flush()
                assert select.select([proc.stdout], [], [], timeout)[0], 'startup timeout'
                event = json.loads(proc.stdout.readline(4096))
                if event['event'] == 'failed':
                    check_failed_exit(proc, 4)
                    if not failure:
                        raise StartupFailure(event['code'])
                    assert event['code'] == failure, event.get('code')
                    if failure_evidence is not None:
                        failure_evidence.extend(event.get('providers', []))
                else:
                    assert not failure, ('expected startup failure', failure)
                    assert event['event'] == 'ready' and event['version'] == 'v1.19.36', event.get('code')
                    assert api('/version')['version'] == 'v1.19.36'
                yield proc
            finally:
                proc.stdin.close()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                    raise
                if race_check:
                    assert not list(Path(work).glob('race-report.*')), 'Go race detector reported concurrent access'
            # Check only after a successful body. Startup failures were checked above.
            if not failure:
                assert proc.returncode == expected_exit, ('unexpected core exit', proc.returncode, expected_exit)


def routed(*rules, selected='A'):
    def node(name, number, **extra):
        return dict(name=name, type='socks5', server=HOST, port=number, udp=True, **extra)
    cfg = config(*rules)
    cfg['proxies'] = [node('A', lab.a), node('B', lab.b), node('Dead', lab.dead),
                      node('Chain', lab.b, **{'dialer-proxy': 'A'}),
                      node('BadFirst', lab.b, **{'dialer-proxy': 'Dead'}),
                      node('BadLast', lab.dead, **{'dialer-proxy': 'A'})]
    if not any(r.endswith(('Chain', 'BadFirst', 'BadLast')) for r in rules):
        cfg['proxies'] = cfg['proxies'][:3]
    cfg['proxy-groups'] = [{'name': 'Pick', 'type': 'select', 'proxies': ['A', 'B'],
                            'empty-fallback': 'REJECT', 'default-selected': selected}]
    return cfg


def check_rule_order(*targets):
    rules = api('/rules')['rules']
    assert [(rule['index'], rule['proxy']) for rule in rules] == list(enumerate((*targets, 'DIRECT')))


def smart_direct(worker, links):
    # The direct resolver is also a sibling-only UDS. Prime that exact cache
    # before any proxy exists. The system resolver has a different cache key.
    def standalone(label, delivered):
        question = bytes([len(label)]) + label + b'\x07example\x03org\0\0\1\0\1'
        data = struct.pack('!6H', 1, 256, 1, 0, 0, 0) + question
        with subprocess.Popen(['/usr/bin/nc', '-U', str(Path(links) / 'direct')],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as client:
            client.stdin.write(struct.pack('!H', len(data)) + data)
            client.stdin.flush()
            assert select.select([client.stdout], [], [], 8)[0]
            reply = client.stdout.read(int.from_bytes(client.stdout.read(2), 'big'))
            if delivered:
                assert reply[3] & 15 == 0 and reply[-4:] == socket.inet_aton(HOST)
            else:
                assert reply[3] & 15 == 2 and reply[6:8] == bytes(2)

    def install(version='', direct=''):
        def server(key, route):
            return dict(ID=key, Enabled=True, Transport='TCP', Address=f'{HOST}:{lab.smart}', Route=route)
        settings = dict(Strategy='smart', ForeignWhenConnected=True, Direct=direct, Foreign='remote',
                        Primary=['local'], Domestic=['local'], Cache=True, Capacity=16, Plaintext=True,
                        Servers=[server('local', 'direct'), server('remote', 'main')])
        request = dict(Op='update', Config=settings, Canary='canary.example.org',
                       Version=version, Routes={'main': 'Pick'} if version else {})
        worker.stdin.write(json.dumps(request).encode() + b'\n')
        worker.stdin.flush()
        assert select.select([worker.stdout], [], [], 5)[0] and json.loads(worker.stdout.readline())['OK']

    def denied(host):
        token = secrets.token_bytes(16)
        with connect(mixed) as client:
            assert handshake(client, target, host)
            try:
                client.sendall(token)
                assert not client.recv(16), 'DIRECT used the disconnected DNS policy'
            except (ConnectionResetError, BrokenPipeError):
                pass
        assert token not in lab.receipts

    start, attempts = len(lab.dns_paths), len(lab.attempts)
    install()
    standalone(b'warm', True)
    standalone(b'warm', True)
    assert lab.dns_paths[start:] == ['']
    lab.dns_held.clear()
    lab.dns_release.clear()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(standalone, b'pending', False)
        try:
            assert lab.dns_held.wait(4)
            with core(routed('DOMAIN-SUFFIX,example.org,DIRECT', 'DOMAIN-SUFFIX,example.cn,DIRECT',
                             'NETWORK,TCP,REJECT'), links=links):
                version = api('/configs')['wayline-dns-version']
                lab.dns_release.set()
                pending.result()
                denied('cold.example.org')
                denied('warm.example.org')
                assert lab.dns_paths[start:] == ['', ''] and len(lab.attempts) == attempts
                probe('', 'local.example.cn')
                assert lab.dns_paths[start:] == ['', '', '']
                install(direct='local')
                probe('', 'cold.example.org')
                assert lab.dns_paths[start:] == [''] * 4 and len(lab.attempts) == attempts
                install(version)
                for host in ('cold.example.org', 'cold.example.org', 'warm.example.org', 'pending.example.org'):
                    probe('', host)
                assert lab.dns_paths[start:] == [''] * 4 + ['A'] * 3
                assert lab.attempts[attempts:] == [('A', 1, HOST, lab.smart)] * 3
        finally:
            lab.dns_release.set()
    print('PASS smart DIRECT: standalone, pending, cold/warm, domestic, explicit and main DNS', flush=True)


def dns_routes():
    # Real sibling processes, a versioned UDS and a synthetic TCP DNS server.
    # Compare DNS traffic with URLTest through the same loaded proxy identity.
    with tempfile.TemporaryDirectory(dir='/private/tmp') as links:
        env = {'HOME': links, 'TMPDIR': links, 'PATH': '/usr/bin:/bin', 'WAYLINE_DNS_DIR': links}
        if race_check:
            env['GORACE'] = 'log_path=./race-report atexit_sleep_ms=50'
        with subprocess.Popen(['/usr/bin/sandbox-exec', '-p', SANDBOX, binary, 'dns'],
                              cwd=links, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as worker:
            # The standalone verifier returns its own ordered results, never DNS rows.
            verification = dict(op='https', domain='verify.example.org', addresses=['::1', HOST])
            worker.stdin.write(json.dumps(verification).encode() + b'\n')
            worker.stdin.flush()
            assert select.select([worker.stdout], [], [], 7)[0], 'HTTPS worker timeout'
            verified = json.loads(worker.stdout.readline())
            assert verified['OK'] and not verified['Records']
            assert [item['Failure'] for item in verified['Web']] == ['skipped', 'skipped']

            def query(version, route, expected):
                before = len(lab.dns_paths)
                server = dict(Transport='TCP', Route='sample', Address=f'{HOST}:{lab.dns}')
                request = dict(Op='measureStream', Config={}, Domain='example.com', Kind='A',
                               Tests=[server], Version=version)
                with subprocess.Popen(worker.args, cwd=links, env=env, stdin=subprocess.PIPE, bufsize=0,
                                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as stream:
                    for frame in (request, dict(index=7, route='sample', proxy=route),
                                  dict(index=8, route='unmapped')):
                        stream.stdin.write(json.dumps(frame).encode() + b'\n')
                    stream.stdin.flush()
                    responses = []
                    for _ in range(2):
                        assert select.select([stream.stdout], [], [], 7)[0], 'DNS worker timeout'
                        responses.append(json.loads(stream.stdout.readline()))
                    records = {item['Index']: item['Records'][0] for item in responses}
                    assert records[8]['Route'] == 'unmapped' and not records[8]['Address']
                    row = records[7]
                assert row['Route'] == 'sample'
                attempt, = row['Probe']['Attempts']
                if expected:
                    assert row['Address'] == {'A': '192.0.2.11', 'B': '192.0.2.12'}[expected]
                    assert attempt['Connected'] and attempt['Chain'][0] == expected
                    assert lab.dns_paths[before:] == [expected]
                else:
                    assert not row['Address'] and not attempt['Connected']
                    assert len(lab.dns_paths) == before

            try:
                with core(routed(), links=links):
                    first = api('/configs')['wayline-dns-version']
                    query(first, 'Pick', 'A')
                    api('/proxies/Pick', 'PUT', {'name': 'B'}, 204)
                    second = api('/configs')['wayline-dns-version']
                    assert first != second
                    query(first, 'Pick', None)
                    query(second, 'Pick', 'B')
                    query(second, 'missing', None)
                    before = len(lab.attempts)
                    delay = f'/proxies/B/delay?timeout=2000&url=http://{HOST}:{lab.target}/check'
                    api(delay, status=400)
                    api(delay + '&generation=1', status=503)
                    assert len(lab.attempts) == before
                    api(delay + '&generation=2')
                    assert lab.attempts[before:] == [('B', 1, HOST, lab.target)]
                    query(second, 'B', 'B')
                with core(routed(), command='measure', links=links):
                    third = api('/configs')['wayline-dns-version']
                    assert third and third not in (first, second)
                    query(second, 'B', None)
                    query(third, 'A', 'A')
                # A real resolver sibling serves only the synthetic core and loopback clients.
                # Do not publish to the system. Exercise cache hits and pending work separately.
                with core(routed('NETWORK,TCP,A'), links=links):
                    version = api('/configs')['wayline-dns-version']
                    server = dict(ID='fixture', Enabled=True, Transport='TCP', Route='sample',
                                  Address=f'{HOST}:{lab.dns}')
                    settings = dict(Primary=['fixture'], Servers=[server], Plaintext=True, Cache=True, Capacity=16)

                    def configure(op, protected=False):
                        request = dict(Op=op, Canary='canary.example.org', Config=settings,
                                       Routes={'sample': 'Pick'} if version else {}, Version=version,
                                       Network=dict(Protected=['example.org'] if protected else []))
                        worker.stdin.write(json.dumps(request).encode() + b'\n')
                        worker.stdin.flush()
                        assert select.select([worker.stdout], [], [], 5)[0]
                        result = json.loads(worker.stdout.readline())
                        assert result['OK']
                        return result

                    resolver = configure('start')['Port']

                    def lookup(label, expected):
                        question = bytes([len(label)]) + label + b'\x07example\x03org\0\0\1\0\1'
                        data = struct.pack('!6H', 1, 256, 1, 0, 0, 0) + question
                        with connect(resolver) as client:
                            client.sendall(struct.pack('!H', len(data)) + data)
                            reply = read(client, int.from_bytes(read(client, 2), 'big'))
                            if expected:
                                assert reply[3] & 15 == 0 and reply[-4:] == socket.inet_aton(expected)
                            else:
                                assert reply[3] & 15 == 2 and reply[6:8] == bytes(2)

                    before = len(lab.dns_paths)
                    lookup(b'warm', '192.0.2.11')
                    settings['Record'] = True
                    assert configure('record')['Size'] == 1
                    lookup(b'warm', '192.0.2.11')
                    hit, = configure('stats')['Records']
                    assert hit['Hit'] and hit['Name'] == 'warm.example.org'
                    settings['Record'] = False
                    assert configure('record')['Size'] == 1
                    lookup(b'warm', '192.0.2.11')
                    stats = configure('stats')
                    assert not stats['Records'] and stats['Hits'] == 2 and stats['Count'] == 3
                    with ThreadPoolExecutor(max_workers=1) as pool:
                        late = pool.submit(lookup, b'pending', None)
                        try:
                            assert lab.dns_held.wait(3)
                            reload(routed('NETWORK,TCP,B', selected='B'))
                            previous, version = version, api('/configs')['wayline-dns-version']
                            assert version != previous
                            lookup(b'warm', None)  # Retired tag cannot serve even a cache hit.
                            configure('update', protected=True)
                            lookup(b'warm', None)
                        finally:
                            lab.dns_release.set()
                        late.result()
                    assert lab.dns_paths[before:] == ['A', 'A']
                    configure('update')
                    lookup(b'warm', '192.0.2.12')
                    lookup(b'pending', '192.0.2.12')
                    assert lab.dns_paths[before:] == ['A', 'A', 'B', 'B']
                    probe('B')

                    # Ask the linked rule resolver only when the predicate permits it.
                    # The SOCKS endpoint handles the domain without a local target lookup.
                    for flag, count, path in [(',no-resolve', 0, 'A'), ('', 1, 'B')]:
                        reload(routed('IP-CIDR,192.0.2.0/24,B' + flag, 'NETWORK,TCP,A', selected='B'))
                        version = api('/configs')['wayline-dns-version']
                        configure('update')
                        check_rule_order('B', 'A')
                        start = len(lab.dns_paths)
                        probe(path, 'route.example.org')
                        assert lab.dns_paths[start:] == ['B'] * count
                    reload(routed('DOMAIN-REGEX,[,A'), status=400)
                    assert api('/configs')['wayline-dns-version'] == version
                    probe('B', 'route.example.org')
                    assert len(lab.dns_paths) == start + 1
                # The resolver survives a controlled restart. Exercise real TCP
                # flows before the host has acknowledged each newly installed graph.
                def graph(flag='', selected='A'):
                    return routed('IP-CIDR,192.0.2.0/24,B' + flag, 'NETWORK,TCP,A', selected=selected)

                def gated():
                    before = len(lab.attempts)
                    queries = len(lab.dns_paths)
                    for host in ['route.example.org', 'cold.example.org']:
                        probe(None, host)
                    assert not any(n == target for _, _, _, n in lab.attempts[before:]), 'IP rule bypass'
                    assert len(lab.dns_paths) == queries, 'stale DNS queried'
                    probe('A')  # Numeric destinations need no DNS.

                def admit(path):
                    version_before = len(lab.dns_paths)
                    configure('update')
                    for _ in range(2):
                        probe('B', 'route.example.org')
                    assert lab.dns_paths[version_before:] == [path], 'expected one cold and one cached lookup'

                def traffic_during_reload():
                    nonlocal version
                    ready, denied, stop = Event(), Event(), Event()
                    before = len(lab.attempts)

                    def stream():
                        while not stop.is_set():
                            token = secrets.token_bytes(16)
                            with connect(mixed) as client:
                                assert handshake(client, target, 'route.example.org')
                                try:
                                    client.sendall(token)
                                    assert read(client, 16) == token
                                except (ConnectionResetError, BrokenPipeError, EOFError):
                                    assert token not in lab.receipts
                                    denied.set()
                                    continue
                                assert lab.receipts[token] == 'B', 'wrong exit during reload'
                                ready.set()

                    with ThreadPoolExecutor(max_workers=1) as pool:
                        active = pool.submit(stream)
                        try:
                            assert ready.wait(4)
                            reload(graph(selected='B'))
                            version = api('/configs')['wayline-dns-version']
                            assert denied.wait(4)
                            ready.clear()
                            configure('update')
                            assert ready.wait(4)
                        finally:
                            stop.set()
                            active.result()
                    assert all(name == 'B' for name, _, _, n in lab.attempts[before:] if n == target)

                for standalone in (True, False):
                    if standalone:
                        version = ''
                        configure('update')
                    with core(graph(), links=links):
                        version = api('/configs')['wayline-dns-version']
                        gated()
                        admit('A')
                        lab.dns_held.clear()
                        lab.dns_release.clear()
                        with ThreadPoolExecutor(max_workers=1) as pool:
                            before = len(lab.attempts)
                            pending = pool.submit(probe, None, 'pending.example.org')
                            try:
                                assert lab.dns_held.wait(3)
                                api('/proxies/Pick', 'PUT', {'name': 'B'}, 204)
                            finally:
                                lab.dns_release.set()
                            pending.result()
                            assert not any(n == target for _, _, _, n in lab.attempts[before:])
                        version = api('/configs')['wayline-dns-version']
                        gated()
                        admit('B')
                        reload(graph(selected='A'))
                        version = api('/configs')['wayline-dns-version']
                        gated()
                        admit('A')
                        traffic_during_reload()
                        reload(graph(',no-resolve'))
                        version = api('/configs')['wayline-dns-version']
                        start = len(lab.dns_paths)
                        probe('A', 'route.example.org')
                        configure('update')
                        probe('A', 'route.example.org')
                        assert len(lab.dns_paths) == start
                smart_direct(worker, links)
                # An HTTP rule set needs its named proxy before Swift can publish
                # the new graph. The node server is direct even during replacement.
                with tempfile.TemporaryDirectory(dir=links) as root:
                    cache = Path(root) / '00000000-0000-4000-8000-000000000001' / 'ProviderCache'
                    cache.mkdir(parents=True, mode=0o700)
                    settings.update(Node='node', Servers=[dict(ID='node', Enabled=True, Transport='TCP',
                                    Route='direct', Address=f'{HOST}:{lab.smart}')], Primary=['node'])
                    version = ''
                    configure('update')
                    for index in range(2):
                        cfg = routed(f'DST-PORT,{target},REJECT', 'RULE-SET,Sites,A')
                        cfg['proxies'][1]['server'] = 'node.example.org'
                        cfg['rule-providers'] = {'Sites': dict(type='http', behavior='domain', proxy='B',
                            url=f'http://{HOST}:{target}/empty{index}', **{'wayline-directory': str(cache)})}
                        calls, attempts = len(lab.dns_paths), len(lab.attempts)
                        with core(cfg, links=links):
                            assert lab.dns_paths[calls:] == [''], lab.dns_paths[calls:]
                            assert lab.attempts[attempts:] == [('B', 1, HOST, target)]
                            version = api('/configs')['wayline-dns-version']
                            configure('update')
                    print('PASS standalone DNS node bootstrap before rule download, cold and replacement', flush=True)

                print('PASS DNS admission: standalone, restart, PUT, reload, in-flight, cold/warm, no-resolve', flush=True)
                print('PASS concurrent DNS, reload, protected network, cache retirement and no-resolve 0/1', flush=True)
            finally:
                worker.stdin.close()
                worker.wait(timeout=5)
            assert worker.returncode == 0 and not list(Path(links).glob('race-report.*'))
    print('PASS live and temporary DNS identity, selector change and stale route rejection', flush=True)


def reload(payload, status=204):
    body = payload if isinstance(payload, str) else json.dumps(payload)
    api('/configs', 'PUT', {'payload': body}, status)


def exchange(sock, path):
    token = secrets.token_bytes(16)
    sock.sendall(token)
    if path is None:
        try:
            assert not sock.recv(16)
        except (ConnectionResetError, TimeoutError):
            pass
        time.sleep(.15)
        assert token not in lab.receipts
    else:
        assert read(sock, 16) == token
        assert lab.receipts[token] == path, ('unexpected TCP path', lab.receipts[token], path)


def probe(path, host=HOST, listener=None, http_connect=False, password=None, authorized=True, number=None, process=None):
    number = number or target
    with connect(listener or mixed) as sock:
        if http_connect:
            header = b''
            if password:
                header = b'Proxy-Authorization: Basic ' + base64.b64encode(b'test:' + password) + b'\r\n'
            sock.sendall(f'CONNECT {host}:{number} HTTP/1.1\r\nHost: {host}:{number}\r\n'.encode()
                         + header + b'\r\n')
            response = b''
            while not response.endswith(b'\r\n\r\n'):
                response += read(sock, 1)
                assert len(response) <= 8192
            assert (b' 200 ' if authorized else b' 403 ' if password else b' 407 ') in response
        else:
            assert bool(handshake(sock, number, host, password=password)) == authorized
        if authorized:
            exchange(sock, path)
            if process:
                assert any(row['metadata']['processPath'] == process and
                           str(row['metadata']['sourcePort']) == str(port(sock))
                           for row in api('/connections')['connections'])


def switch_with_pending_reply(sock, relay, change, expected):
    lab.held.clear()
    lab.release.clear()
    token = b'hold:' + secrets.token_bytes(16)
    sock.sendto(bytes(3) + address(HOST, target) + token, (HOST, relay))
    try:
        assert lab.held.wait(2) and lab.receipts[token] == expected
        change()
    finally:
        lab.release.set()
    assert not select.select([sock], [], [], .45)[0], 'stale UDP response crossed route change'


def udp_cases():
    block = f'DST-PORT,{blocked},REJECT'
    with core(config(block)), bind(socket.SOCK_DGRAM) as u, connect(socks) as control:
        relay = handshake(control, port(u), cmd=3)[1]
        assert relay == socks
        send_packet(u, relay, target, True)
        send_packet(u, relay, blocked, False)
        switch_with_pending_reply(u, relay, lambda: reload(config('NETWORK,UDP,REJECT')), '')
        send_packet(u, relay, target, False)
    with core(routed(f'DST-PORT,{target},A', f'DST-PORT,{blocked},B')):
        with bind(socket.SOCK_DGRAM) as u, connect(mixed) as control:
            assert handshake(control, port(u), cmd=3)[1] == mixed
            for _ in range(2):
                send_packet(u, mixed, target, True, 'A')
                send_packet(u, mixed, blocked, True, 'B')
            # Reuse both endpoints. Only the inbound listener changes.
            reload(routed(f'IN-PORT,{mixed},A', f'IN-PORT,{socks},B'))
            with connect(socks) as other:
                assert handshake(other, port(u), cmd=3)[1] == socks
                send_packet(u, mixed, target, True, 'A')
                send_packet(u, socks, target, True, 'B')
                send_packet(u, mixed, target, True, 'A')
            reload(routed('NETWORK,UDP,Pick'))
            send_packet(u, mixed, target, True, 'A')
            switch_with_pending_reply(u, mixed, lambda: api('/proxies/Pick', 'PUT', {'name': 'B'}, 204), 'A')
            send_packet(u, mixed, target, True, 'B')
            reload(routed('NETWORK,UDP,Dead'))
            start = len(lab.attempts)
            send_packet(u, mixed, target, False)
            assert {r[0] for r in lab.attempts[start:]} == {'dead'}
    print('PASS UDP direct, rejection, A/B SOCKS relay, same source across targets and listeners, reload and selection', flush=True)
    with core(config(auth=True)):
        assert api('/configs')['wayline-udp'] is False
        for number in (socks, mixed):
            with bind(socket.SOCK_DGRAM) as u, connect(number) as c:
                send_packet(u, number, target, False)
                handshake(c, port(u), cmd=3, password=b'dummy')
                send_packet(u, number, target, False)
        for listener, is_http in ((http, True), (socks, False), (mixed, True), (mixed, False)):
            for password in (None, b'wrong', b'dummy'):
                probe('', listener=listener, http_connect=is_http, password=password, authorized=password == b'dummy')
    print('PASS authenticated HTTP/SOCKS/Mixed and blocked UDP', flush=True)


def fixtures(program):
    buf = ctypes.create_string_buffer(4096)
    assert ctypes.CDLL('/usr/lib/libproc.dylib').proc_pidpath(os.getpid(), buf, len(buf)) > 0
    ports = [str(x) for x in (http, socks, mixed, lab.a, lab.b, lab.dead, target)]
    for case in ('rule', 'global', 'direct', 'chain', 'udpChain', 'dead', 'udp', 'fallback', 'app', 'cross', 'crossDNS'):
        command = [program.resolve(strict=True), case, *ports]
        if case == 'app':
            command.append(buf.value.decode())
        if case == 'crossDNS':
            other_dns = lab.listener('smart')
            command.extend([str(lab.smart), str(other_dns)])
        with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
            payload = subprocess.check_output(command, timeout=30, cwd=tmp, stderr=subprocess.DEVNULL,
                                              env={'HOME': tmp, 'TMPDIR': tmp, 'PATH': '/usr/bin:/bin'})
        with core(payload):
            assert api('/configs')['mode'].lower() == 'rule'
            if case in ('udp', 'fallback'):
                with bind(socket.SOCK_DGRAM) as u, connect(socks) as c:
                    assert handshake(c, port(u), cmd=3)
                    send_packet(u, socks, target, False)
                    if case == 'udp':
                        send_packet(u, socks, blocked, True)
            elif case == 'crossDNS':
                for path, host, resolver in [('A', DOMAIN, lab.smart), ('B', HOST, other_dns)]:
                    start = len(lab.dns_ports)
                    probe(path, host)
                    assert set(lab.dns_ports[start:]) == {resolver}
            elif case == 'udpChain':
                with bind(socket.SOCK_DGRAM) as u, connect(mixed) as c:
                    assert handshake(c, port(u), cmd=3)
                    send_packet(u, mixed, target, True, 'AB')
            elif case == 'dead':
                start = len(lab.attempts)
                probe(None)
                assert {r[0] for r in lab.attempts[start:]} == {'dead'}
            elif case == 'chain':
                start = len(lab.attempts)
                probe('AB', DOMAIN)
                assert lab.attempts[start:] == [('A', 1, HOST, lab.b), ('B', 1, DOMAIN, target)]
            else:
                for listener, is_http in ((http, True), (socks, False), (mixed, True), (mixed, False)):
                    probe('A', DOMAIN, listener, is_http, process=buf.value.decode() if case == 'app' else None)
                probe('' if case == 'direct' else 'B')
                if case == 'app':
                    probe('B', DOMAIN, number=blocked)
        print('PASS Swift compiler → check → run → target:', case, flush=True)

    # Add and remove application rules on a running core. The same target
    # must change exits, including when the process check is nested.
    path = buf.value.decode()
    for mode in ('strict', 'always'):
        base = routed('NETWORK,TCP,B')
        base['find-process-mode'] = mode
        with core(base):
            probe('B', DOMAIN)
            for predicate in (f'PROCESS-PATH,{path}', f'PROCESS-NAME,{Path(path).name}'):
                rule = f'AND,((NETWORK,TCP),({predicate})),A'
                reload(dict(base, rules=[rule, *base['rules']]))
                probe('A', DOMAIN, process=path)
            reload(dict(base, rules=['PROCESS-NAME,example.invalid,A', *base['rules']]))
            probe('B', DOMAIN, process=path)
            reload(base)
            probe('B', DOMAIN)
        print('PASS process rule reload, path, name and negative match:', mode, flush=True)


def tcp_cases():
    rule = 'NETWORK,TCP,Pick'
    graph = routed(rule)
    graph['proxy-groups'].append(dict(graph['proxy-groups'][0], name='Second'))
    graph['proxies'].append(dict(graph['proxies'][0], name='wl_n_probe'))
    graph['proxies'].append(dict(graph['proxies'][1], name='wl_chain_probe', **{'dialer-proxy': 'A'}))
    with bind() as h, bind() as s, bind() as m, core(
            dict(graph, **{'port': port(h), 'socks-port': port(s), 'mixed-port': port(m)}), command='measure'):
        info = api('/configs')
        assert not any(info[k] for k in ('mixed-port', 'port', 'socks-port'))
        path = f'/proxies/A/delay?generation=1&url=http://{HOST}:{target}/204&timeout=60000'
        with ThreadPoolExecutor(max_workers=20) as workers:
            assert all(result['delay'] > 0 for result in workers.map(api, [path] * 20))
        api('/connections', status=403)
        api('/wayline/check', 'POST', {}, status=403)
        custom = dict(address=f'http://{HOST}:{target}/204', method='HEAD', proxy='wl_n_probe',
                      timeout=60, generation=info['wayline-generation'])
        start = len(lab.attempts)
        response = api('/wayline/probe', 'POST', custom)
        assert response['Code'] == 204 and response['Milliseconds'] > 0
        assert lab.attempts[start:] == [('A', 1, HOST, target)]
        for bad in (dict(proxy='DIRECT'), dict(proxy=''), dict(method='GET'), dict(follow=True)):
            api('/wayline/probe', 'POST', dict(custom, **bad), status=403)
        assert api('/wayline/probe', 'POST', dict(custom, proxy='wl_unknown'))['Failure']
        assert 'RelayMS' not in response and 'ExitMS' not in response
        start = len(lab.attempts)
        chain = dict(custom, proxy='wl_chain_probe')
        with ThreadPoolExecutor(max_workers=4) as workers:
            reports = list(workers.map(lambda _: api('/wayline/probe', 'POST', chain), range(8)))
        assert all(r['Code'] == 204 and min(r['Milliseconds'], r['RelayMS'], r['ExitMS']) > 0 for r in reports)
        assert sorted(lab.attempts[start:]) == [('A', 1, HOST, lab.b)] * 8 + [('B', 1, HOST, target)] * 8
        del graph['proxies'][-2:]
        api('/configs', 'PUT', {}, status=403)
        print('PASS standalone delay without inbound listeners', flush=True)
    with core(graph):
        assert uds.stat().st_mode & 0o077 == 0
        # A sibling process at the same UID cannot operate the parent's socket.
        subprocess.run([sys.executable, '-I', '-B', '-c', """
import socket, sys
with socket.socket(socket.AF_UNIX) as s:
    s.settimeout(2)
    s.connect(sys.argv[1])
    try:
        s.sendall(b'GET /version HTTP/1.0\\r\\n\\r\\n')
        if s.recv(1): sys.exit(1)
    except (BrokenPipeError, ConnectionResetError):
        pass
""", str(uds)], timeout=5, check=True, cwd=uds.parent, env={'HOME': str(uds.parent)})
        assert api('/proxies/Pick')['now'] == 'A'
        assert api(f'/proxies/A/delay?generation=1&url=http://{HOST}:{target}/204&timeout=3000')['delay'] > 0
        check = dict(address=f'http://{HOST}:{target}/204', method='GET', timeout=2, generation=1)
        report = api('/wayline/check', 'POST', check)
        assert report['Code'] == 204 and report['Exit'] == 'A' and report['Rule']
        direct = api('/wayline/check', 'POST', dict(check, proxy='DIRECT', method='HEAD'))
        assert direct['Code'] == 204 and direct['Exit'] == 'DIRECT'
        for bad in (dict(method='PUT'), dict(timeout=60), dict(address='file:///invalid'),
                    dict(address=f'http://test@{HOST}:{target}'), dict(proxy='GLOBAL')):
            api('/wayline/check', 'POST', dict(check, **bad), status=400)
        api('/upgrade', 'POST', status=403)
        probe('A')
        api('/proxies/Pick', 'PUT', {'name': 'B'}, 204)
        api('/proxies/Second', 'PUT', {'name': 'B'}, 204)
        api('/proxies/Pick', 'PUT', {'name': 'Missing'}, 400)
        assert api('/configs')['wayline-generation'] == 3
        assert api('/wayline/check', 'POST', check)['Failure']
        assert api('/wayline/check', 'POST', dict(check, generation=3))['Exit'] == 'B'
        print('PASS HTTP service checks, forced direct, invalid targets and selection change', flush=True)
        assert api('/proxies/Second')['now'] == 'B'
        assert api('/proxies/Pick')['now'] == 'B'
        with connect(socks) as old:
            assert handshake(old, target)
            exchange(old, 'B')
            row = next(r for r in api('/connections')['connections'] if str(r['metadata']['sourcePort']) == str(port(old)))
            for bad in ('rules: [', routed('NETWORK,TCP,Missing'), routed(rule, selected='Missing')):
                reload(bad, 400)
                probe('B')
            changed = routed(rule, selected='B')
            changed['proxy-groups'][0]['proxies'] = ['A']
            reload(changed, 400)
            probe('B')
            changed['proxy-groups'][0]['default-selected'] = 'A'
            changed['proxies'] = changed['proxies'][:1]
            reload(changed)
            assert api('/proxies/Pick')['all'] == ['A']
            probe('A')
            reload(routed('NETWORK,TCP,A', rule, selected='B'))
            probe('A')
            exchange(old, 'B')
            api('/connections/' + row['id'], 'DELETE', status=204)
            assert old.recv(1) == b''
        reload(routed('NETWORK,TCP,Chain'), 409)
        probe('A')
    for node in ('Dead', 'BadFirst', 'BadLast'):
        with core(routed('NETWORK,TCP,' + node)):
            start = len(lab.attempts)
            probe(None)
            assert {x[0] for x in lab.attempts[start:]} == ({'dead', 'A'} if node == 'BadLast' else {'dead'})
    print('PASS manual member, invalid reload, rule order, preserved TCP, close, failed hops', flush=True)


def lifecycle():
    # A failure in the last listener must release all earlier ones.
    for key, kind in (('port', socket.SOCK_STREAM), ('socks-port', socket.SOCK_STREAM),
                      ('socks-port', socket.SOCK_DGRAM), ('mixed-port', socket.SOCK_STREAM),
                      ('mixed-port', socket.SOCK_DGRAM)):
        cfg = config()
        with bind(kind) as blocker:
            number = cfg[key] = port(blocker)
            if kind == socket.SOCK_STREAM:
                blocker.listen()
            with core(cfg, failure=f'port_occupied:{number}'):
                pass
            if kind == socket.SOCK_DGRAM:
                # Authenticated listeners still reserve the datagram port.
                with core(dict(config(auth=True), **{key: number}), failure=f'port_occupied:{number}'):
                    pass
        with core(cfg) as child:
            probe('', listener=cfg['mixed-port'])
            child.terminate()
            assert child.wait(timeout=3) == 0
    with core(config(), expected_exit=-9) as child, bind(socket.SOCK_DGRAM) as occupied:
        cfg = config('NETWORK,TCP,REJECT')
        cfg['mixed-port'] = port(occupied)
        reload(cfg, 409)
        reload(config(auth=True), 409)
        reload(dict(config(), ipv6=True), 409)
        probe('')
        # Exit mid-upload. Never assume a missing response implies success.
        with socket.socket(socket.AF_UNIX) as pending:
            pending.settimeout(3)
            pending.connect(str(uds))
            pending.sendall(b'PUT /configs HTTP/1.1\r\nHost: core\r\nContent-Length: 100\r\n\r\n{')
            time.sleep(.08)
            with bind(socket.SOCK_DGRAM) as client:
                send_packet(client, mixed, target, True)
            child.kill()
            child.wait(timeout=3)
    with core(config()):
        probe('')
    print('PASS partial startup, listener/auth reload rejected, EOF, TERM, KILL and restart', flush=True)


def provider_routes():
    def graph(pool, group, rule_set, server):
        cfg = config('RULE-SET,' + rule_set + ',' + group, 'NETWORK,TCP,REJECT')
        member = dict(name='Member', type='socks5', server=HOST, port=server)
        cfg['proxy-providers'] = {pool: dict(type='inline', payload=[member])}
        cfg['proxy-groups'] = [{'name': group, 'type': 'select', 'use': [pool],
                                'empty-fallback': 'REJECT', 'default-selected': 'Member'}]
        cfg['rule-providers'] = {rule_set: dict(type='inline', behavior='classical',
                                                payload=['DOMAIN,' + DOMAIN])}
        return cfg

    first = graph('Pool', 'Pick', 'Rules', lab.a)
    renamed = graph('Pool2', 'Pick2', 'Rules2', lab.b)
    with core(first):
        check_rule_order('Pick', 'REJECT')
        probe('A', DOMAIN)
        reload(renamed, status=409)
        probe('A', DOMAIN)
    with core(renamed):
        check_rule_order('Pick2', 'REJECT')
        probe('B', DOMAIN)
        probe(None)
        reload(routed('NETWORK,TCP,A'), status=409)
        probe('B', DOMAIN)
    with core(routed('NETWORK,TCP,A')):
        probe('A', DOMAIN)
        assert all('Pick2' not in item for item in api('/proxies')['proxies'])
    print('PASS renamed inline pool and classical rules, rejected hot swap, restart and removal A/B/A', flush=True)


def external_provider(program, fixture):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from threading import Thread

    class Feed(BaseHTTPRequestHandler):
        count = 0
        members = [("A", lab.a), ("B", lab.b), ("C", lab.dead)]

        def do_GET(self):
            Feed.count += 1
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps({"proxies": [
                dict(name=name, type="socks5", server=HOST, port=endpoint)
                for name, endpoint in Feed.members
            ]}).encode())

        def log_message(self, *_):
            pass

    with tempfile.TemporaryDirectory() as root, ThreadingHTTPServer((HOST, 0), Feed) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        source = f"""
base: &base {{type: http, interval: 3600}}
proxy-providers:
  Pool:
    <<: *base
    url: http://localhost:{server.server_port}/feed
    health-check: {{enable: false, tolerance: 50}}
    override: {{additional-prefix: 'N-', client-fingerprint: chrome}}
proxy-groups:
  - {{name: Pick, type: select, include-all: true, filter: '^N-[AB]'}}
rules: ['DOMAIN,{DOMAIN},Pick', 'MATCH,Pick']
"""
        owner = "00000000-0000-4000-8000-000000000001"
        env = dict(os.environ, WAYLINE_POOL_ROOT=root, WAYLINE_POOL_PORT=str(mixed), WAYLINE_POOL_ID=owner,
                   WAYLINE_POOL_ORIGIN=f"http://127.0.0.1:{lab.target}/config")
        def compile_source(text, **options):
            return subprocess.check_output([fixture, "--provider"], input=text.encode(), env=dict(env, **options))
        def preview_group(config):
            preview = subprocess.check_output(["/usr/bin/sandbox-exec", "-p", SANDBOX, program, "preview"],
                                              input=config, cwd=root, env=dict(HOME=root, TMPDIR=root))
            return next(iter(json.loads(preview)["groups"].items()))

        # No preview or cached members. The feed itself matches Pick.
        with tempfile.TemporaryDirectory() as cold:
            with core(compile_source(source, WAYLINE_POOL_ROOT=cold), program=program):
                state, = api("/wayline/groups").values()
                assert [m["Name"] for m in state["Members"]] == ["N-A", "N-B"]
                probe("A", DOMAIN)
                assert Feed.count == 1
        Feed.count = 0
        with tempfile.TemporaryDirectory() as cold:
            reject = source.replace("include-all: true", "include-all: true, empty-fallback: REJECT")
            with core(compile_source(reject, WAYLINE_POOL_ROOT=cold), program=program):
                state, = api("/wayline/groups").values()
                assert state["Failed"] and not state["Members"]
                probe(None)
                assert Feed.count == 0
        print("PASS cold provider download and explicit REJECT without preview", flush=True)
        cfg = compile_source(source)
        group, state = preview_group(cfg)
        assert [m["Name"] for m in state["Members"]] == ["N-A", "N-B"]
        pick = state["Members"][1]["ID"]
        assert Feed.count == 1
        with core(cfg, program=program):
            probe("A", DOMAIN)
            api("/proxies/" + group, "PUT", {"name": pick}, 204)
            assert api("/wayline/groups")[group]["Current"] == pick
            probe("B", DOMAIN)
            assert Feed.count == 1
        saved = compile_source(source, WAYLINE_POOL_PIN=pick)
        server.shutdown()
        server.server_close()
        with core(saved, program=program):
            assert api("/wayline/groups")[group]["Current"] == pick
            probe("B", DOMAIN)
        with core(cfg, program=program):
            probe("A", DOMAIN)
        assert Feed.count == 1

        class IPv6Server(ThreadingHTTPServer):
            address_family = socket.AF_INET6

        with IPv6Server(("::1", 0), Feed) as server6:
            Thread(target=server6.serve_forever, daemon=True).start()
            try:
                source6 = source.replace(f"localhost:{server.server_port}", f"[::1]:{server6.server_port}")
                # Check disabled first so a cached response cannot mask a failed dial.
                _, disabled = preview_group(compile_source(source6, WAYLINE_POOL_IPV6="0"))
                assert disabled["Failed"] and not disabled["Members"] and Feed.count == 1
                _, enabled = preview_group(compile_source(source6))
                assert not enabled["Failed"] and Feed.count == 2
                assert [m["Name"] for m in enabled["Members"]] == ["N-A", "N-B"]
            finally:
                server6.shutdown()

        # Even a fresh HTTP cache without the pin isn't proof of removal.
        with ThreadingHTTPServer((HOST, 0), Feed) as latest:
            Thread(target=latest.serve_forever, daemon=True).start()
            try:
                base = f"http://{HOST}:{latest.server_port}"
                changed_url = source.replace(f"http://localhost:{server.server_port}", base)
                changed_url = changed_url.replace("    override:", "    proxy: DIRECT\n    override:")
                for index, pin in enumerate((pick, pick.split(".")[0])):
                    single = changed_url.replace("/feed", f"/feed{index}")
                    Feed.members = [("A", lab.a), ("C", lab.dead)]
                    _, cached = preview_group(compile_source(single))
                    assert [m["Name"] for m in cached["Members"]] == ["N-A"]
                    Feed.members = [("A", lab.a), ("B", lab.b)]
                    count = Feed.count
                    with core(compile_source(single, WAYLINE_POOL_PIN=pin), program=program):
                        assert Feed.count == count + 1 and not api("/configs")["wayline-resets"]
                        probe("B", DOMAIN)
                # Fresh caches already contain the selected identity. Even a
                # legacy digest must not refresh the other pool in either order.
                dual = single.replace("  Pool:", f"  Other: {{type: http, interval: 3600, url: {base}/other, proxy: DIRECT}}\n  Pool:")
                for order in ("Pool, Other", "Other, Pool"):
                    both = dual.replace("include-all: true, filter: '^N-[AB]'", f"use: [{order}]")
                    _, cached = preview_group(compile_source(both))
                    assert pick in [m["ID"] for m in cached["Members"]]
                    count = Feed.count
                    for pin in (pick, pick.split(".")[0]):
                        with core(compile_source(both, WAYLINE_POOL_PIN=pin), program=program):
                            probe("B", DOMAIN)
                        assert Feed.count == count
                print("PASS scoped and legacy cached choices, both pool orders, no unrelated download", flush=True)
            finally:
                latest.shutdown()

        # A namesake appears earlier, then the saved member vanishes.
        directory = Path(root) / owner / "Providers"
        directory.mkdir(exist_ok=True)
        def replace(name, members):
            temp = directory / "new"
            temp.write_text(json.dumps({"proxies": [
                dict(name=title, type="socks5", server=HOST, port=endpoint) for title, endpoint in members
            ]}))
            temp.replace(directory / name)
        replace("first", [("A", lab.a)])
        replace("second", [("B", lab.b)])
        files = """
proxy-providers:
  First: {type: file, path: first}
  Second: {type: file, path: second}
proxy-groups:
  - {name: Pick, type: select, proxies: [DIRECT], use: [First, Second]}
  - {name: Parent, type: select, proxies: [Pick]}
rules: ['MATCH,Parent']
"""
        with core(compile_source(files), program=program):
            key, value = next((k, v) for k, v in api("/wayline/groups").items() if len(v["Members"]) == 3)
            choice = value["Members"][-1]["ID"]
        with core(compile_source(files, WAYLINE_POOL_PIN=choice), program=program):
            def changed(names):
                for _ in range(60):
                    result = api("/wayline/groups")[key]
                    if [m["Name"] for m in result["Members"]] == names:
                        return result
                    time.sleep(.1)
                raise AssertionError("provider update not observed")
            probe("B", DOMAIN)
            replace("first", [("B", lab.a), ("A", lab.a)])
            assert changed(["DIRECT", "B", "A", "B"])["Current"] == choice
            probe("B", DOMAIN)
            replace("second", [("C", lab.b)])
            current = changed(["DIRECT", "B", "A", "C"])
            assert current["Current"] == "DIRECT"
            assert api("/configs")["wayline-resets"] == {key: choice}
            probe("")
            api("/proxies/" + key, "PUT", {"name": choice}, 400)
            replace("second", [("B", lab.b)])
            assert changed(["DIRECT", "B", "A", "B"])["Current"] == "DIRECT"
            probe("")
            api("/proxies/" + key, "PUT", {"name": current["Members"][1]["ID"]}, 204)
            probe("A", DOMAIN)

        # Compile both entries in Swift. Only the personal rule for target
        # requires a proxy, even when the subscription uses the same Outer.
        for ordinary in ("Outer", "Pick", None):
            shared = files.replace("name: Parent", "name: Mid").replace("rules: ['MATCH,Parent']", f"""
  - {{name: Outer, type: select, proxies: [Mid]}}
rules: ['DST-PORT,{lab.other},{ordinary or 'Outer'}', 'MATCH,Outer']""")
            replace("first", [("A", lab.a)])
            replace("second", [("B", lab.b)])
            config_bytes = compile_source(shared, WAYLINE_POOL_PIN=choice,
                                          WAYLINE_POOL_REQUIRED=str(target) if ordinary else "global")
            with core(config_bytes, program=program):
                probe("B")
                probe("B", number=lab.other)
                replace("second", [("C", lab.b)])
                assert changed(["DIRECT", "A", "C"])["Current"] == "DIRECT"
                probe(None)
                probe("" if ordinary else None, number=lab.other)
                for number, allowed in [(target, False), (lab.other, ordinary is not None)]:
                    with bind(socket.SOCK_DGRAM) as udp, connect(mixed) as control:
                        assert handshake(control, port(udp), cmd=3)[1] == mixed
                        send_packet(udp, mixed, number, allowed)
            with core(config_bytes, program=program, failure="provider_selection"):
                pass
    print("PASS provider preview, shared and independent rule entries, global TCP/UDP and offline restart", flush=True)
    return "T18/external_provider"


def provider_http_cache():
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from threading import Thread

    hits = []
    first = f"socks5://{HOST}:{lab.a}#A".encode()
    second = base64.b64encode(f"socks5://{HOST}:{lab.b}#A".encode())
    responses = [(200, first), (304, b""), (503, second), (200, b"broken"),
                 (200, second), (200, second), (200, first), (503, b"private-body")]

    class Feed(BaseHTTPRequestHandler):
        def do_GET(self):
            hits.append(self.headers.get("If-None-Match"))
            status, body = responses[len(hits) - 1]
            self.send_response(status)
            self.send_header("ETag", f'"v{len(hits)}"')
            self.send_header("Content-Length", str(len(body) + int(len(hits) == 5)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with tempfile.TemporaryDirectory() as root, ThreadingHTTPServer((HOST, 0), Feed) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            folder = Path(root).resolve() / "00000000-0000-4000-8000-000000000001" / "ProviderCache"
            folder.mkdir(parents=True)
            pool = "wl_pd_" + "1" * 32
            cfg = config("NETWORK,TCP,Pick")
            options = {"type": "http", "url": f"http://localhost:{server.server_port}/pool",
                       "proxy": "DIRECT", "wayline-directory": str(folder), "interval": 0,
                       "override": {"additional-prefix": "N-"}}
            cfg["proxy-providers"] = {pool: options}
            pick = {"name": "Pick", "type": "select", "use": [pool], "empty-fallback": "REJECT"}
            cfg["proxy-groups"] = [pick]
            with core(cfg):
                member, = api("/wayline/groups")["Pick"]["Members"]
                assert member["Name"] == "N-A"
                pick["wayline-selected"] = member["ID"]
                probe("A", DOMAIN)
            cached, = folder.iterdir()
            assert cached.stat().st_mode & 0o777 == 0o600
            for count in range(1, 8):
                if count == 7:
                    cached.write_bytes(b"broken")
                elif count > 1:
                    time.sleep(.01)
                    options["wayline-refresh"] = str(time.time_ns() // 1_000_000)
                with core(cfg):
                    assert api("/wayline/groups")["Pick"]["Current"] == member["ID"]
                    events = api("/wayline/events?after=0")["events"]
                    if count == 1:
                        assert any(e.get("message") == "[Provider] P1 cache_hit" for e in events)
                        assert not any("download_started" in e.get("message", "") for e in events)
                    if count in (3, 4, 5):
                        reason = {3: "HTTP 503", 4: "content", 5: "EOF"}[count]
                        assert any(e["code"] == "warning" and e.get("message") == "[Provider] P1 failed " + reason
                                   for e in events), count
                    probe("B" if count == 6 else "A", DOMAIN)
                assert len(hits) == count, hits
                assert cached.read_bytes() == (second if count == 6 else first)
            assert hits == [None] + ['"v1"'] * 5 + [None], hits
            # A required choice on a cold cache fails before the controller can be sampled.
            options["url"] += "?token=private"
            evidence = []
            with core(cfg, failure="provider_failed", failure_evidence=evidence):
                assert evidence == [
                    "[Provider] P1 cache_missing", "[Provider] P1 cache_unusable",
                    "[Provider] P1 download_started configured_proxy direct",
                    "[Provider] P1 failed HTTP 503",
                    "[Provider] P1 members 0 group G2 Selector members 0 fallback Reject",
                ]
            assert len(hits) == 8
        finally:
            server.shutdown()
    print("PASS HTTP validator across restarts, damaged response, interrupted read and recovery", flush=True)


def provider_http_owners():
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from threading import Barrier, Thread

    class Feed(BaseHTTPRequestHandler):
        def do_GET(self):
            owner = self.headers["X-Source"]
            name, tag = versions[owner]
            if fail_write:
                folders[owner].chmod(0o500)
            condition = self.headers.get("If-None-Match")
            hits.append((owner, condition))
            if concurrent:
                concurrent.wait(timeout=5)
            unchanged = condition == tag
            self.send_response(304 if unchanged else 200)
            self.send_header("ETag", tag)
            self.end_headers()
            if not unchanged:
                self.wfile.write(f"socks5://{HOST}:{lab.a}#{name}".encode())

        def log_message(self, *_):
            pass

    def refresh(owners):
        nonlocal concurrent
        hits.clear()
        concurrent = Barrier(2) if len(owners) == 2 else None
        cfg = config(f"NETWORK,TCP,{owners[0]}")
        cfg["proxy-providers"], cfg["proxy-groups"] = {}, []
        time.sleep(.01)
        stamp = str(time.time_ns() // 1_000_000)
        for owner in owners:
            pool = "wl_pd_" + owner.lower() * 32
            cfg["proxy-providers"][pool] = {
                "type": "http", "url": f"http://{HOST}:{server.server_port}/pool", "proxy": "DIRECT",
                "header": {"X-Source": [owner]}, "wayline-directory": str(folders[owner]),
                "wayline-refresh": stamp, "interval": 0,
            }
            cfg["proxy-groups"].append({"name": owner, "type": "select", "use": [pool], "empty-fallback": "REJECT"})
        with core(cfg):
            groups = api("/wayline/groups")
            members = {key: [m["Name"] for m in groups[key]["Members"]] for key in owners}
        assert sorted(k for k, _ in hits) == sorted(owners), hits
        return members, dict(hits)

    hits, concurrent, fail_write = [], None, False
    with ThreadingHTTPServer((HOST, 0), Feed) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            for same_dir, seed in [(False, "Seed"), (False, "Other"), (True, "Seed")]:
                with tempfile.TemporaryDirectory() as root:
                    folders = {}
                    versions = {"A": ("Seed", '"A"'), "B": (seed, '"B"')}
                    for i, owner in enumerate("AB", 1):
                        key = 1 if same_dir else i
                        folders[owner] = Path(root).resolve() / f"00000000-0000-4000-8000-{key:012d}" / "ProviderCache"
                        folders[owner].mkdir(parents=True, exist_ok=True)
                        assert refresh(owner) == ({owner: [versions[owner][0]]}, {owner: None})
                    versions = {"A": ("Alpha", '"B"'), "B": ("Beta", '"A"')}
                    combined = refresh("AB")
                    separate = {owner: refresh(owner) for owner in "AB"}
                    assert combined[0] == {"A": ["Alpha"], "B": ["Beta"]}, (combined, separate)
                    for owner, (name, tag) in versions.items():
                        assert combined[1][owner] in (None, f'"{owner}"'), combined
                        members, conditions = separate[owner]
                        assert members == {owner: [name]} and conditions[owner] in (None, tag), separate
                        assert refresh(owner) == ({owner: [name]}, {owner: tag})

                    # Deny publication only after the Core has staged the old response.
                    versions["A"] = ("Third", '"C"')
                    fail_write = True
                    try:
                        assert refresh("A") == ({"A": ["Alpha"]}, {"A": '"B"'})
                    finally:
                        folders["A"].chmod(0o700)
                        fail_write = False
                    assert refresh("A") == ({"A": ["Third"]}, {"A": '"B"'})
                    assert refresh("A") == ({"A": ["Third"]}, {"A": '"C"'})
        finally:
            server.shutdown()
    print("PASS concurrent same-URL providers, isolated validators and independent restarts", flush=True)


def provider_pins():
    with tempfile.TemporaryDirectory() as root:
        folder = Path(root).resolve() / "00000000-0000-4000-8000-000000000001" / "Providers"
        folder.mkdir(parents=True)
        pool = "wl_pd_" + "1" * 32
        cfg = config(f"DST-PORT,{lab.other},Pick", "NETWORK,TCP,Outer", "NETWORK,UDP,Outer")
        cfg["proxy-providers"] = {pool: {
            "type": "file", "path": "pool.yaml", "wayline-directory": str(folder),
            "override": {"proxy-name": [{"pattern": "^[AB]$", "target": "Same"}]},
        }}
        pick = {"name": "Pick", "type": "select", "use": [pool], "filter": ".*", "empty-fallback": "REJECT"}
        outer = {"name": "Outer", "type": "select", "proxies": ["Pick"], "empty-fallback": "REJECT"}
        cfg["proxy-groups"] = [pick, outer]

        def publish(*nodes):
            members = [dict(name=title, type="socks5", server=HOST, port=endpoint) for title, endpoint in nodes]
            members.append(dict(name="Local", type="direct"))
            temp = folder / "new"
            temp.write_text(json.dumps({"proxies": members}))
            temp.replace(folder / "pool.yaml")

        def state():
            return api("/wayline/groups")["Pick"]

        publish(("B", lab.b))
        with core(cfg):
            saved, local = [m["ID"] for m in state()["Members"]]
            api("/proxies/Pick", "PUT", {"name": local}, 204)
            probe("")
        # Only the ordinary rule may use the native COMPATIBLE fallback
        # when a running group loses all matching proxies.
        outer["wayline-require-proxy"] = True
        del pick["empty-fallback"]
        pick["filter"] = "^Same$"
        with core(cfg):
            probe("B")
            publish()
            for _ in range(60):
                if not state()["Members"]:
                    break
                time.sleep(.1)
            assert not state()["Members"]
            probe(None)
            probe("", number=lab.other)
            with bind(socket.SOCK_DGRAM) as udp, connect(mixed) as control:
                assert handshake(control, port(udp), cmd=3)[1] == mixed
                send_packet(udp, mixed, target, False)
                send_packet(udp, mixed, lab.other, True)
        pick.update({"empty-fallback": "REJECT", "filter": ".*"})
        publish(("B", lab.b))
        pick["wayline-selected"] = saved
        with core(cfg):
            probe("B")
            api("/proxies/Pick", "PUT", {"name": local}, 400)
            assert state()["Current"] == saved
            probe("B")
            # A named direct adapter becomes the native default on refresh.
            publish()
            for _ in range(60):
                if state()["Current"] == local:
                    break
                time.sleep(.1)
            assert state()["Current"] == local
            probe(None)
            api("/wayline/selections", "GET", None, 400)
            probe("", number=lab.other)
            with bind(socket.SOCK_DGRAM) as udp, connect(mixed) as control:
                assert handshake(control, port(udp), cmd=3)[1] == mixed
                send_packet(udp, mixed, target, False)
                send_packet(udp, mixed, lab.other, True)
            publish(("B", lab.b))
            for _ in range(60):
                if len(state()["Members"]) == 2:
                    break
                time.sleep(.1)
            assert api("/configs")["wayline-resets"] == {"Pick": saved}
            api("/proxies/Pick", "PUT", {"name": saved}, 204)
            assert not api("/configs")["wayline-resets"]
            probe("B")
        # Rejecting a required DIRECT is a routing decision. It must not
        # count as a dial failure or trigger the group's health threshold.
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from threading import Thread

        class Health(BaseHTTPRequestHandler):
            hits = []
            def do_HEAD(self):
                Health.hits.append(self.path)
                self.send_response(204)
                self.end_headers()

            def log_message(self, *_):
                pass

        with ThreadingHTTPServer((HOST, 0), Health) as server:
            Thread(target=server.serve_forever, daemon=True).start()
            lab.feed = server.server_port
            try:
                cfg["proxy-groups"] = [pick, outer, {
                    "name": "Balance", "type": "load-balance", "strategy": "round-robin",
                    "proxies": ["Outer"], "url": f"http://{HOST}:{lab.feed}/health",
                    "interval": 600, "max-failed-times": 2, "empty-fallback": "REJECT"},
                    {"name": "Required", "type": "select", "proxies": ["Balance"],
                     "wayline-require-proxy": True, "empty-fallback": "REJECT"}]
                cfg["rules"] = ["NETWORK,TCP,Required", "MATCH,REJECT"]
                del outer["wayline-require-proxy"]
                publish(("B", lab.b))
                with core(cfg):
                    probe("B")
                    count = len(Health.hits)
                    # B accepts health traffic but refuses this target.
                    probe(None, number=lab.dead)
                    for _ in range(50):
                        if len(Health.hits) > count:
                            break
                        time.sleep(.1)
                    assert len(Health.hits) > count, Health.hits
                    time.sleep(1)
                    publish()
                    for _ in range(60):
                        if state()["Current"] == local:
                            break
                        time.sleep(.1)
                    assert state()["Current"] == local
                    count = len(Health.hits)
                    for _ in range(4):
                        api("/wayline/groups")
                    for _ in range(3):
                        probe(None)
                    time.sleep(.5)
                    assert len(Health.hits) == count, Health.hits
            finally:
                lab.feed = None
                server.shutdown()
        cfg["proxy-groups"] = [pick, outer]
        cfg["rules"] = config("NETWORK,TCP,Outer")["rules"]
        outer["wayline-require-proxy"] = True
        print("PASS required refusal without health traffic, real failure triggers native HEAD", flush=True)
        publish()
        with core(cfg, failure="provider_selection"):
            pass
        publish(("B", lab.b))
        pick["wayline-selected"] = local
        with core(cfg, failure="provider_selection"):
            pass
        del outer["wayline-require-proxy"]
        cfg["rules"] = config("NETWORK,TCP,Outer")["rules"]
        pick["wayline-selected"] = saved
        # Filtering hides a member without deleting its identity. Keep the
        # unselected group unbound and its original pin available for repair.
        outer["proxies"] = ["DIRECT", "Pick"]
        for definition in (pick, cfg["proxy-providers"][pool]):
            previous = definition.get("filter")
            definition["filter"] = "^Local$"
            with core(cfg):
                assert not state()["Current"] and not api("/configs")["wayline-resets"], (definition is pick, state(), api("/configs")["wayline-resets"])
                api("/proxies/Outer", "PUT", {"name": "Pick"}, 400)
                probe("")
            if previous is None:
                del definition["filter"]
            else:
                definition["filter"] = previous
        outer["proxies"] = ["Pick"]
        # Legacy digest-only identity can be confirmed by a previous publication.
        pick["wayline-selected"] = saved.split(".")[0]
        with core(cfg):
            probe("B")
            publish(("B", lab.a), ("Other", lab.b))
            for _ in range(60):
                if len(state()["Members"]) == 3:
                    break
                time.sleep(.1)
            assert state()["Current"] == saved
            probe("A")
            publish()
            for _ in range(60):
                if state()["Current"] == local:
                    break
                time.sleep(.1)
            assert state()["Current"] == local
            probe("")
        pick["wayline-selected"] = saved
        publish(("B", lab.b))
        with core(cfg):
            probe("B")
            publish(("A", lab.a), ("B", lab.b), ("Other", lab.b))
            for _ in range(60):
                updated = state()
                if len(updated["Members"]) == 3:
                    break
                time.sleep(.1)
            assert [m["Name"] for m in updated["Members"]] == ["Same", "Other", "Local"]
            probe(None)
            assert not updated["Current"] and updated["Members"][0]["Ambiguous"]
            api("/proxies/Pick", "PUT", {"name": saved}, 400)
            api("/proxies/Pick", "PUT", {"name": updated["Members"][1]["ID"]}, 204)
            probe("B")
        with core(cfg, failure="provider_selection"):
            pass
        # Unselected child is stale. Reject switching into it without
        # publishing the change. A fresh choice repairs the same graph.
        outer["proxies"] = ["A", "Pick"]
        cfg["proxies"] = [dict(name="A", type="socks5", server=HOST, port=lab.a)]
        with core(cfg):
            assert api("/wayline/selections") == {"Outer": "A", "Pick": ""}
            probe("A")
            api("/proxies/Outer", "PUT", {"name": "Pick"}, 400)
            probe("A")
            api("/proxies/Pick", "PUT", {"name": state()["Members"][1]["ID"]}, 204)
            api("/proxies/Outer", "PUT", {"name": "Pick"}, 204)
            probe("B")
        (folder / "pool.yaml").unlink()
        with core(cfg):
            assert state()["Failed"] and not state()["Current"]
            api("/proxies/Outer", "PUT", {"name": "Pick"}, 400)
            probe("A")
        outer["proxies"] = ["Pick"]
        publish(("A", lab.a), ("B", lab.b))
        del pick["wayline-selected"]
        with core(cfg):
            probe("A")
            # A raw Core graph can close a cycle across a selector and a
            # fallback transport even when neither edge alone is cyclic.
            pick.update({"filter": "^Missing$", "empty-fallback": "B"})
            cfg["proxies"].append(dict(name="B", type="socks5", server=HOST, port=lab.b,
                                       **{"dialer-proxy": "Pick"}))
            reload(cfg, 409)
            probe("A")
        with core(cfg, failure="provider_selection"):
            pass
        # Follow a real empty-fallback relay through a long selector chain.
        cfg = routed("NETWORK,TCP,Empty")
        cfg["proxy-providers"] = {pool: {"type": "file", "path": "pool.yaml", "wayline-directory": str(folder)}}
        cfg["proxies"].append(dict(name="Exit", type="socks5", server=HOST, port=lab.b,
                                   **{"dialer-proxy": "Hop63"}))
        groups = cfg["proxy-groups"]
        for i in range(64):
            groups.append({"name": f"Hop{i}", "type": "select", "proxies": [f"Hop{i-1}" if i else "A"],
                           "empty-fallback": "REJECT"})
        groups.append({"name": "Empty", "type": "select", "use": [pool],
                       "filter": "^Missing$", "empty-fallback": "Exit"})
        with core(cfg):
            assert not api("/wayline/selections")["Empty"]
            probe("AB")
        groups[1]["wayline-selected"] = ""
        with core(cfg, failure="provider_selection"):
            pass

        # A rejected hot replacement leaves the prior required graph live.
        cfg = routed("NETWORK,TCP,Outer")
        child = cfg["proxy-groups"][0]
        child["proxies"].append("DIRECT")
        cfg["proxy-groups"].append(outer)
        outer["proxies"] = ["Pick"]
        outer["wayline-require-proxy"] = True
        with core(cfg):
            probe("A")
            child["default-selected"] = "DIRECT"
            reload(cfg, 400)
            probe("A")
            child["default-selected"] = "B"
            reload(cfg)
            probe("B")
            api("/proxies/Pick", "PUT", {"name": "DIRECT"}, 400)
            probe("B")

        # Inspecting a required path never consumes a round-robin turn.
        cfg = routed("NETWORK,TCP,Pick")
        cfg["proxy-groups"] = [{"name": "Pick", "type": "load-balance", "strategy": "round-robin",
                                "url": f"http://{HOST}:{target}/204", "interval": 60,
                                "proxies": ["A", "B"], "empty-fallback": "REJECT", "wayline-require-proxy": True}]

        def sequence(counts):
            paths = []
            with core(cfg):
                for count in counts:
                    for _ in range(count):
                        api("/wayline/selections")
                    with connect(mixed) as sock:
                        assert handshake(sock, target)
                        token = secrets.token_bytes(16)
                        sock.sendall(token)
                        assert read(sock, 16) == token
                        paths.append(lab.receipts[token])
            return paths
        before = sequence([0] * 4)
        after = sequence([1, 3, 5, 7])
        assert set(before) == {"A", "B"} and after == before, (before, after)
    print("PASS 64-hop fallback relay, round-robin observation, rename collision and required TCP/UDP exits", flush=True)



def concurrent_reload():
    # Disjoint adapter names expose mixed old/new graphs. Either proxy is
    # valid while switching. A transient rejection is safe, DIRECT never is.
    def graph(name, number):
        result = config('NETWORK,TCP,' + name)
        result['proxies'] = [dict(name=name, type='socks5', server=HOST, port=number)]
        return result

    left, right = graph('A', lab.a), graph('B', lab.b)
    tokens = [secrets.token_bytes(16) for _ in range(100)]

    def request(token):
        with connect(socks) as client:
            assert handshake(client, target)
            try:
                client.sendall(token)
                assert read(client, len(token)) == token
            except (EOFError, ConnectionResetError, BrokenPipeError):
                return 0
            return 1

    with core(left), ThreadPoolExecutor(max_workers=4) as workers:
        probe('A')
        jobs = [workers.submit(request, token) for token in tokens]
        for _ in range(15):
            reload(right)
            reload(left)
        assert sum(job.result() for job in jobs) > 0
        assert all(lab.receipts.get(token) in (None, 'A', 'B') for token in tokens)
        probe('A')
    print('PASS disjoint proxy graphs under simultaneous requests, no DIRECT delivery', flush=True)


def udp_expiry():
    with core(config()) as child, bind(socket.SOCK_DGRAM) as client:
        def sample():
            buf = ctypes.create_string_buffer(65536)
            n = ctypes.CDLL('/usr/lib/libproc.dylib').proc_pidinfo(child.pid, 1, 0, buf, len(buf))
            assert n > 0
            active = len(api('/connections')['connections'] or [])
            return active, n // 8, api('/wayline/stats')['goroutines']

        # mihomo lazily starts max(4, GOMAXPROCS) persistent UDP workers.
        send_packet(client, mixed, target, True)
        initial = sample()
        for _ in range(32):
            send_packet(client, mixed, target, True)
            reload(config())
        peak = sample()
        assert peak[0] == 32, peak
        deadline = time.monotonic() + 75
        while time.monotonic() < deadline:
            time.sleep(2)
            last = sample()
            if last[0] == 0 and last[1] <= initial[1] + 3 and last[2] <= initial[2] + 4:
                print('PASS UDP idle expiry (connections, FDs, goroutines)', initial, peak, last)
                return
        raise AssertionError((initial, peak, last))


def stress():
    for _ in range(30):
        with core(config()):
            probe('')
    with core(config()) as child:
        def sample():
            time.sleep(.5)
            stats = subprocess.check_output(['/bin/ps', '-o', 'rss=,%cpu=', '-p', str(child.pid)]).decode().split()
            buf = ctypes.create_string_buffer(65536)
            size = ctypes.CDLL('/usr/lib/libproc.dylib').proc_pidinfo(child.pid, 1, 0, buf, len(buf))
            assert size > 0
            print('RSS (KiB), CPU (%), open FDs, goroutines:', *stats, size // 8,
                  api('/wayline/stats')['goroutines'], flush=True)
            return size // 8

        baseline = sample()
        for batch in range(10):
            for i in range(10):
                reload(config('NETWORK,UDP,REJECT') if i % 2 else config())
                for _ in range(10):
                    probe('')
                    api('/connections')
            if batch in (0, 4):
                sample()
        assert sample() < baseline + 16
    print('PASS 30 starts, 100 reloads, 1000 requests and snapshots', flush=True)


def automatic_chains(fixture):
    ports = [str(x) for x in (http, socks, mixed, lab.a, lab.b, lab.dead, target)]
    for case in ('fallbackChain', 'fastChain'):
        with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
            payload = subprocess.check_output([fixture.resolve(strict=True), case, *ports], timeout=30, cwd=tmp,
                                              env={'HOME': tmp, 'TMPDIR': tmp, 'PATH': '/usr/bin:/bin'})
        assert payload.count(b'https://example.org/204') == 1
        payload = payload.replace(b'https://example.org/204', f'http://{HOST}:{target}/204'.encode())
        start = len(lab.attempts)
        with core(payload):
            group = api('/rules')['rules'][0]['proxy']
            for _ in range(150):
                state = api('/proxies/' + group)
                bad, good = state['all']
                if state['now'] == good and api('/proxies/' + good)['history']:
                    break
                time.sleep(.1)
            else:
                raise AssertionError(case)
            assert api('/proxies/' + bad)['history'][-1]['delay'] == 0
            assert ('A', 1, HOST, lab.b) in lab.attempts[start:]
            assert ('B', 1, HOST, target) in lab.attempts[start:]
            probe('AB', DOMAIN)
        print('PASS Swift full-chain health and routing', case, flush=True)


def automatic():
    for kind in ('fallback', 'url-test'):
        cfg = routed('NETWORK,TCP,Pick')
        cfg['proxy-groups'] = [{'name': 'Pick', 'type': kind, 'proxies': ['Dead', 'B'],
                                'url': f'http://{HOST}:{target}/204', 'interval': 60,
                                'empty-fallback': 'REJECT'}]
        with core(cfg):
            # URLTest.Now caches the result for ten seconds. Wait for actual
            # samples before querying it, including the first failed member.
            for _ in range(150):
                good = api('/proxies/B')['history']
                bad = api('/proxies/Dead')['history']
                if good and bad and good[-1]['delay'] > 0 and bad[-1]['delay'] == 0 and api('/proxies/Pick')['now'] == 'B':
                    break
                time.sleep(.1)
            else:
                raise AssertionError(kind)
            probe('B')
        print('PASS controlled health checks', kind, flush=True)


def main():
    global http, socks, mixed, target, blocked, binary, lab, race_check
    if not __debug__ or os.geteuid() == 0:
        raise RuntimeError('run unprivileged, without -O')
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument('binary', type=Path)
    parser.add_argument('fixture', type=Path, nargs='?')
    parser.add_argument('--stress', action='store_true')
    parser.add_argument('--udp-expiry', action='store_true')
    parser.add_argument('--race', action='store_true')
    args = parser.parse_args()
    race_check = args.race
    binary = args.binary.resolve(strict=True)
    with Lab() as lab:
        target, blocked = lab.target, lab.other
        with bind() as h, bind() as s, bind() as m:
            http, socks, mixed = map(port, (h, s, m))
            with bind(socket.SOCK_DGRAM, socks), bind(socket.SOCK_DGRAM, mixed):
                pass
        if args.udp_expiry:
            udp_expiry()
            return
        if not race_check:
            lifecycle()
        dns_routes()
        provider_routes()
        provider_pins()
        provider_http_cache()
        provider_http_owners()
        udp_cases()
        tcp_cases()
        concurrent_reload()
        if args.fixture:
            fixtures(args.fixture)
            external_provider(binary, args.fixture)
            automatic()
            automatic_chains(args.fixture)
        if args.stress:
            stress()


if __name__ == '__main__':
    main()
