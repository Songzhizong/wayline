"""Process-level check of the managed Core, loopback-only.

Use the actual controller, graph, in-process DNS and Mihomo stack. Compile a
disposable overlay for the identity, route and interface boundaries.
With --cross-uid, only the service workspace path and device/network are
substituted. Run from a trusted checkout with noninteractive sudo.
The managed production path has no fixture switch or injected descriptor.
"""
import argparse
from contextlib import contextmanager, nullcontext
import json
import os
from pathlib import Path
import secrets
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time
import uuid

import run
from loopback import HOST, Lab, bind, connect, port, read


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise RuntimeError(f'Fixture needs review near {old[:36]}')
    return text.replace(old, new)


SUDO = ['/usr/bin/sudo', '-n']


@contextmanager
def service_workspace():
    # A separate root-owned tree, never the installed service's namespace.
    path = subprocess.check_output([*SUDO, '/usr/bin/mktemp', '-d', '/private/tmp/wlr.XXXXXXXX'], text=True)
    base = Path(path.strip())
    if base.parent != Path('/private/tmp') or not base.name.startswith('wlr.') or base.lstat().st_uid != 0:
        raise RuntimeError('invalid service workspace')
    try:
        subprocess.run([*SUDO, '/bin/chmod', '0711', base], check=True)
        yield base
    finally:
        subprocess.run([*SUDO, '/bin/rm', '-rf', base], check=True)


def fixture(work, service=None):
    source = Path(__file__).resolve().parents[2] / 'WaylineCore'
    replacements = {}
    for filename in ['run.go', 'dns_link.go', 'tun_session_darwin.go']:
        path = source / filename
        code = path.read_text()
        if filename == 'run.go':
            code = replace_once(code, '/private/var/run/wl-', str((service or work) / 'wl-'))
            if not service:
                code = replace_once(code, 'os.Getuid() != 0 || os.Geteuid() != 0', 'os.Getuid() == 0 || os.Geteuid() == 0')
                code = replace_once(code, 'managed != (os.Geteuid() == 0)', 'managed != (os.Getenv("WAYLINE_APP_PID") != "")')
                code = replace_once(code, 'ownedDirectory(dir, 0, 0700)', 'ownedDirectory(dir, uint32(os.Getuid()), 0700)')
        elif filename == 'dns_link.go':
            if service:
                continue
            code = replace_once(code, 'supervised == nil && cred.Uid == 0', 'supervised == nil && cred.Uid == uint32(os.Getuid())')
        elif filename == 'tun_session_darwin.go':
            code = replace_once(code, '"github.com/metacubex/mihomo/component/dialer"', '')
            first = code.index('lock, err := lockNativeTUN()')
            end = code.index('func (d *dailyAttachment) watch(', first)
            code = code[:first] + '''pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
                if err != nil || pair[0] <= 2 { return "device" }
                dev, err := net.InterfaceByName("lo0")
                if err != nil { return "device" }
                d.device = *dev
                d.exit = dev.Index
                dailyResolver.begin(resolver.DefaultResolver, d.ready, d.lifetime)
                opts := nativeTUNOptions(ipv6)
                opts.Device, opts.FileDescriptor = "lo0", pair[0]
                opts.AutoRoute, opts.AutoDetectInterface, opts.RecvMsgX = false, false, false
                d.stack, err = sing_tun.New(opts, &d.ingress)
                if err != nil { return nativeListenerFailure(err) }
                d.fixtureSocket = pair[1]
                return ""
            }

            ''' + code[end:]
            code = replace_once(code, 'type dailyAttachment struct {', 'type dailyAttachment struct {\nfixtureSocket int')
            code = replace_once(code, 'func (d *dailyAttachment) close() string {',
                                'func (d *dailyAttachment) close() string {\nif d.fixtureSocket > 2 { defer unix.Close(d.fixtureSocket) }')
        if not service and filename in ('run.go', 'dns_link.go'):
            code = replace_once(code, 'ownedDirectory(root, 0, 0711)', 'ownedDirectory(root, uint32(os.Getuid()), 0711)')
        target = work / filename
        target.write_text(code)
        replacements[str(path)] = str(target)
    overlay = work / 'overlay.json'
    overlay.write_text(json.dumps({'Replace': replacements}))
    output = work / 'core'
    subprocess.run(['go', 'build', '-mod=vendor', '-buildvcs=false', '-overlay', overlay,
                    '-o', output, '.'], cwd=source, check=True, env=dict(os.environ, GOPROXY='off', GOWORK='off'))
    return output


def event(child):
    assert select.select([child.stdout], [], [], 8)[0], 'response timeout'
    data = child.stdout.readline(4096)
    assert data, 'worker exited'
    return json.loads(data)


@contextmanager
def launch(binary, mode, cwd, env, supervised=False, privileged=False):
    args = ['/usr/bin/sandbox-exec', '-p', run.SANDBOX, binary, mode]
    env = {**env, 'TMPDIR': str(cwd), 'HOME': str(cwd), 'PATH': str(cwd)}
    if privileged:
        assert supervised and mode == 'run-managed-v1'
        # Only root can enter private. Pass a clean environment after sudo.
        args = [*SUDO, '/bin/sh', '-c', 'cd "$1" && shift && exec "$@"', 'fixture', cwd,
                '/usr/bin/env', '-i', *(f'{k}={v}' for k, v in env.items()), *args]
        cwd = cwd.parent
    elif supervised:
        # The real controller peer is not the Core's parent.
        host = 'import subprocess,sys,os; p=subprocess.Popen(sys.argv[1:]); os.close(0); os.close(1); sys.exit(p.wait())'
        args = [sys.executable, '-I', '-c', host] + args
    with subprocess.Popen(args, cwd=cwd, env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as child:
        try:
            yield child
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=6)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
                raise


def put(path, payload, expected=204):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(5)
        sock.connect(str(run.uds))
        client = run.HTTPConnection('localhost', timeout=5)
        client.sock = sock
        client.request('PUT', path, json.dumps(dict(payload=payload)))
        response = client.getresponse()
        body = response.read()
        assert response.status == expected, (path, response.status, body[:64])
        client.close()


def check_tcp(client, path):
    data = secrets.token_bytes(16)
    client.sendall(data)
    assert read(client, 16) == data and run.lab.receipts[data] == path


def dns_policy(session, version, status=204):
    server = dict(ID='fixture', Name='Sample DNS', Enabled=True, Transport='TCP', Route='sample', Address=f'{HOST}:{run.lab.dns}')
    config = dict(Primary=['fixture'], Servers=[server], Plaintext=True, Cache=True, Capacity=32)
    run.api('/wayline/tun/dns', 'PUT', dict(session=session, config=config, routes={'sample': 'Pick'},
                                            network={}, version=version), status)
    return config


def session_dns(session, version, op='stats', status=200, **fields):
    return run.api('/wayline/tun/dns/session', 'POST', dict(session=session, version=version, op=op, **fields), status)


def check_https(version, expected, session=None):
    endpoint = '/wayline/tun/dns/probe'
    query = dict(op='https', domain='verify.example.org', follow=True,
                 addresses=['203.0.113.20', '127.0.0.1', '2001:db8::12'])
    body = dict(version=version, query=query)
    if session:
        body.update(session=session, revision=1)
        run.api(endpoint, 'POST', dict(body, revision=0), 409)
        run.api(endpoint, 'POST', dict(version=version, query=query), 409)
        direct = dict(query, follow=False, addresses=['127.0.0.1'])
        assert run.api(endpoint, 'POST', dict(body, query=direct))['Web'][0]['Failure'] == 'skipped'
    run.api(endpoint, 'POST', dict(body, version='stale'), 409)
    before = len(run.lab.https_hellos)
    count = len(run.lab.dns_paths)
    results = run.api(endpoint, 'POST', body)['Web']
    assert [r['Failure'] for r in results] == ['closed', 'skipped', 'closed'], results
    assert results[0]['Stage'] == 'tls'
    assert sorted(run.lab.https_hellos[before:]) == [(expected, '2001:db8::12'), (expected, '203.0.113.20')]
    assert len(run.lab.dns_paths) == count


def check_dns(expected, *, pooled=False):
    count = len(run.lab.dns_paths)
    with connect(run.mixed) as client:
        assert run.handshake(client, run.lab.target, 'route.example.org')
        check_tcp(client, expected if pooled else 'A')
    assert run.lab.dns_paths[count:] == [expected], run.lab.dns_paths


def ready(proc, config):
    data = json.dumps(config).encode()
    proc.stdin.write(struct.pack('!I', len(data)) + data)
    proc.stdin.flush()
    return event(proc)


def wait_for(test):
    until = time.monotonic() + 5
    while not test():
        assert time.monotonic() < until
        time.sleep(.05)


def check_publication(root, name, protected):
    path = root / name
    value = os.readlink(path)
    assert path.lstat().st_uid == os.getuid()
    if protected:
        try:
            path.unlink()
        except PermissionError:
            pass
        else:
            raise AssertionError('desktop could replace ' + name)
    return value


def exercise(binary, work, *, pooled, service=None):
    with Lab() as run.lab:
        with bind() as a, bind() as b, bind() as c:
            run.http, run.socks, run.mixed = map(port, (a, b, c))
        config = run.routed('IP-CIDR,192.0.2.0/24,Outer' if pooled else 'IP-CIDR,192.0.2.0/24,A', 'NETWORK,TCP,Outer' if pooled else 'NETWORK,TCP,Pick')
        if pooled:
            # A full provider replacement still requires a restart. Changing
            # one member must update both the nested rule and the DNS outlet.
            config['proxy-providers'] = {'Pool': dict(type='inline', payload=config.pop('proxies')[:2])}
            config['proxy-groups'] = [
                {'name': 'Pick', 'type': 'select', 'use': ['Pool'],
                 'empty-fallback': 'REJECT', 'default-selected': 'A'},
                {'name': 'Outer', 'type': 'select', 'proxies': ['Pick'],
                 'empty-fallback': 'REJECT', 'default-selected': 'Pick'}]
        config['rules'][:0] = ['DOMAIN,verify.example.org,Pick', 'DST-PORT,443,REJECT']
        session = str(uuid.uuid4()).upper()
        root = (service or work) / ('wl-' + session)
        private = root / 'private'
        grant = root / 'grant'
        if service:
            for path, mode in [(root, '0711'), (private, '0700')]:
                subprocess.run([*SUDO, '/bin/mkdir', '-m', mode, path], check=True)
        else:
            root.mkdir()
            root.chmod(0o711)
            private.mkdir()

        def revoke():
            if service:
                subprocess.run([*SUDO, '/bin/rm', grant], check=True)
            else:
                grant.unlink()

        links = Path('/private/tmp/wld-' + session)
        links.mkdir()
        try:
            env = dict(WAYLINE_DNS_DIR=str(links))
            owner = dict(env, WAYLINE_APP_UID=str(os.getuid()), WAYLINE_APP_PID=str(os.getpid()))
            run.uds = root / 'core.sock'
            with launch(binary, 'run-managed-v1', private, owner, supervised=True, privileged=bool(service)) as proc:
                startup = ready(proc, config)
                assert startup['event'] == 'ready', startup.get('code')
                peer = check_publication(root, 'peer', service)
                assert peer.split(':')[0] == str(os.getpid()) and int(peer.split(':')[1]) != proc.pid
                if service:
                    assert private.stat().st_uid == 0 and not os.access(private, os.X_OK)
                else:
                    assert not (private / 'core.sock').exists()
                for name in ['core.sock', 'dial']:
                    assert (root / name).is_socket() and (root / name).stat().st_mode & 0o777 == 0o600
                # A process with the same UID but a different PID cannot use the controller.
                other = subprocess.run(['/usr/bin/nc', '-U', str(run.uds)], capture_output=True,
                                       input=b'GET /version HTTP/1.0\r\n\r\n', timeout=3)
                assert other.stdout == b''
                with connect(run.mixed) as existing:
                    assert run.handshake(existing, run.lab.target)
                    check_tcp(existing, 'A')
                    for turn in range(3):
                        before = run.api('/configs')
                        assert not before['tun']['enable']
                        if turn == 0:
                            check_https(before['wayline-dns-version'], 'A')
                        ident = str(uuid.uuid4()).upper()
                        put('/wayline/tun', ident, 409)
                        if service:
                            subprocess.run([*SUDO, '/bin/ln', '-s', ident, grant], check=True)
                        else:
                            os.symlink(ident, grant)
                        put('/wayline/tun', ident)
                        if service:
                            assert (root / 'mounted').lstat().st_uid == 0
                        else:
                            assert os.readlink(root / 'mounted') == ident
                        put('/wayline/tun/stop', str(uuid.uuid4()).upper(), 409)
                        actual = run.api('/configs')
                        assert check_publication(root, 'dns-version', service) == actual['wayline-dns-version']
                        assert actual['tun']['session'] == ident
                        assert actual['wayline-generation'] == before['wayline-generation']
                        assert not (root / 'egress').exists()
                        for name in ['rule', 'node', 'direct', 'dns-ready']:
                            assert not os.path.lexists(links / name)
                        version = actual['wayline-dns-version']
                        dns_policy(str(uuid.uuid4()).upper(), version, 409)
                        dns_policy(ident, 'stale', 409)
                        run.api('/wayline/tun/dns', 'PUT', dict(session=ident, config={}, routes={},
                                                                  network={'conflict': True}, version=version), 400)
                        if turn != 2:
                            policy = dns_policy(ident, version)
                            dns_policy(ident, version, 409)
                            assert not session_dns(ident, version)['Recording']
                            policy.update(Record=True)
                            session_dns(ident, version, 'update', config=policy, revision=1)
                            session_dns(ident, version, 'update', 409, config=policy, revision=1)
                            probe = dict(session=ident, version=version, revision=1,
                                         query=dict(op='measure', domain='example.com', kind='A', tests=policy['Servers']))
                            endpoint = '/wayline/tun/dns/probe'
                            run.api(endpoint, 'POST', dict(probe, revision=0), 409)
                            for op in ('measure', 'probe'):
                                probe['query']['op'] = op
                                count = len(run.lab.dns_paths)
                                row = run.api(endpoint, 'POST', probe)['Records'][0]
                                assert row['Route'] == 'sample' and row['Status'] == 'NOERROR'
                                assert run.lab.dns_paths[count:] == ['A' if turn == 0 else 'B']
                            if turn == 0:
                                check_https(version, 'A', ident)
                            # Measure a candidate on the opposite path without changing Pick.
                            candidate = dict(policy['Servers'][0], Route='temporary')
                            node = dict(name='Candidate', type='socks5', server=HOST,
                                        port=run.lab.b if turn == 0 else run.lab.a)
                            request = dict(probe, query=dict(probe['query'], op='measure', tests=[candidate]),
                                           proxy=json.dumps([node]))
                            count = len(run.lab.dns_paths)
                            row = run.api(endpoint, 'POST', request)['Records'][0]
                            assert row['Route'] == 'temporary' and row['Status'] == 'NOERROR'
                            assert run.lab.dns_paths[count:] == ['B' if turn == 0 else 'A']
                            node['dialer-proxy'] = 'Pick'
                            run.api(endpoint, 'POST', dict(request, proxy=json.dumps([node])), 400)
                            assert run.api('/configs') == actual
                            assert session_dns(ident, version)['Count'] == 0
                            check_dns('A' if turn == 0 else 'B', pooled=pooled)
                            stats = session_dns(ident, version)
                            assert stats['Count'] >= 1 and stats['Recording']
                            assert any(row['Name'] == 'route.example.org' and row['Source'] == 'Sample DNS'
                                       and row['Transport'] == 'TCP' for row in stats['Records'])
                            assert not session_dns(ident, version, after=stats['Cursor'])['Records']
                            assert session_dns(ident, version, 'clear')['Size'] == 0
                            assert session_dns(ident, version, 'erase')['Count'] == stats['Count']
                        if turn == 0:
                            run.api('/proxies/Pick', 'PUT', {'name': 'Missing'}, 400)
                            if pooled:
                                run.reload(config, 409)
                            assert run.api('/configs') == actual
                            run.api('/proxies/Pick', 'PUT', {'name': 'B'}, 204)
                            changed = run.api('/configs')
                            assert check_publication(root, 'dns-version', service) == changed['wayline-dns-version']
                            assert changed['wayline-generation'] == 2 and changed['tun']['session'] == ident
                            dns_policy(ident, version, 409)
                            dns_policy(ident, changed['wayline-dns-version'])
                            session_dns(ident, version, 'update', 409, config=policy, revision=2)
                            run.api(endpoint, 'POST', probe, 409)
                            rotated = session_dns(ident, changed['wayline-dns-version'])
                            assert rotated['Recording'] and rotated['Count'] == 0
                            check_dns('B', pooled=pooled)
                            if not pooled:
                                run.reload(run.routed('IP-CIDR,192.0.2.0/24,A', 'NETWORK,TCP,Pick', selected='B'))
                                updated = run.api('/configs')
                                version = updated['wayline-dns-version']
                                assert updated['tun']['session'] == ident and version != changed['wayline-dns-version']
                                assert check_publication(root, 'dns-version', service) == version
                                dns_policy(ident, version)
                                check_dns('B', pooled=pooled)
                            with connect(run.mixed) as new:
                                assert run.handshake(new, run.lab.target)
                                check_tcp(new, 'B')
                            put('/wayline/tun/stop', ident)
                        revoke()
                        wait_for(lambda: not run.api('/configs')['tun']['enable'])
                        assert not (root / 'mounted').is_symlink()
                        dns_policy(ident, version, 409)
                        check_tcp(existing, 'A')
                        assert os.readlink(root / 'peer') == peer
                    if service:
                        proc.stdin.close()
                    else:
                        proc.terminate()
                    proc.wait(timeout=3)
                    wait_for(lambda: not run.uds.exists())
                    wait_for(lambda: not (root / 'peer').is_symlink())
        finally:
            for name in ['rule', 'node', 'direct', 'dns-ready']:
                (links / name).unlink(missing_ok=True)
            links.rmdir()


if __name__ == '__main__':
    if not __debug__ or os.geteuid() == 0:
        raise RuntimeError('requires an unprivileged macOS user and assertions')
    parser = argparse.ArgumentParser()
    parser.add_argument('--cross-uid', action='store_true', help='run isolated managed Core as root using sudo -n')
    options = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='wm.', dir='/private/tmp') as scratch, \
            (service_workspace() if options.cross_uid else nullcontext()) as service:
        folder = Path(scratch)
        binary = fixture(folder, service)
        for pooled in (False, True):
            exercise(binary, folder, pooled=pooled, service=service)
    print('PASS managed Core, controller peer, DNS version, nested selection, TCP continuity, revoke, in-process DNS and parent loss')
