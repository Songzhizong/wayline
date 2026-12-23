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


@contextmanager
def core(payload, failure=False, program=None, command="run"):
    global uds
    with tempfile.TemporaryDirectory(dir='/tmp') as work:
        uds = Path(work) / 'core.sock'
        env = {'HOME': work, 'TMPDIR': work, 'PATH': '/usr/bin:/bin'}
        if race_check:
            env['GORACE'] = 'log_path=./race-report atexit_sleep_ms=50'
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        with subprocess.Popen(['/usr/bin/sandbox-exec', '-p', SANDBOX, program or binary, command],
                              cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as proc:
            try:
                proc.stdin.write(struct.pack('!I', len(data)) + data)
                proc.stdin.flush()
                assert select.select([proc.stdout], [], [], 12)[0], 'startup timeout'
                event = json.loads(proc.stdout.readline(4096))
                if failure:
                    assert event['event'] == 'failed' and proc.wait(timeout=4) != 0
                else:
                    assert event['event'] == 'ready' and event['version'] == 'v1.19.35', event.get('code')
                    assert api('/version')['version'] == 'v1.19.35'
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
                    assert proc.returncode == 0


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
            reload(routed('NETWORK,UDP,Pick'))
            send_packet(u, mixed, target, True, 'A')
            switch_with_pending_reply(u, mixed, lambda: api('/proxies/Pick', 'PUT', {'name': 'B'}, 204), 'A')
            send_packet(u, mixed, target, True, 'B')
            reload(routed('NETWORK,UDP,Dead'))
            start = len(lab.attempts)
            send_packet(u, mixed, target, False)
            assert {r[0] for r in lab.attempts[start:]} == {'dead'}
    print('PASS UDP direct, rejection, A/B SOCKS relay, same source across targets, reload and selection', flush=True)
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
    for case in ('rule', 'global', 'direct', 'chain', 'udpChain', 'dead', 'udp', 'fallback', 'app', 'cross'):
        command = [program.resolve(strict=True), case, *ports]
        if case == 'app':
            command.append(buf.value.decode())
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
        path = f'/proxies/A/delay?url=http://{HOST}:{target}/204&timeout=60000'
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
        assert api(f'/proxies/A/delay?url=http://{HOST}:{target}/204&timeout=3000')['delay'] > 0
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
    for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        with bind(kind, mixed), core(config(), failure=True):
            pass
        with core(config()) as child:
            probe('')
            child.terminate()
            assert child.wait(timeout=3) == 0
    with core(config()) as child, bind(socket.SOCK_DGRAM) as occupied:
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
            assert child.wait(timeout=3) == -9
    with core(config()) as child:
        probe('')
    assert child.returncode == 0
    print('PASS partial startup, listener/auth reload rejected, EOF, TERM, KILL and restart', flush=True)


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
        with core(config()) as child:
            probe('')
        assert child.returncode == 0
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


def automatic(program):
    for kind in ('fallback', 'url-test'):
        cfg = routed('NETWORK,TCP,Pick')
        cfg['proxy-groups'] = [{'name': 'Pick', 'type': kind, 'proxies': ['Dead', 'B'],
                                'url': f'http://{HOST}:{target}/204', 'interval': 60,
                                'empty-fallback': 'REJECT'}]
        with core(cfg, program=program.resolve(strict=True)):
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
    parser.add_argument('--groups', type=Path)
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
        udp_cases()
        tcp_cases()
        concurrent_reload()
        if args.fixture:
            fixtures(args.fixture)
        if args.groups:
            automatic(args.groups)
        if args.stress:
            stress()


if __name__ == '__main__':
    main()
