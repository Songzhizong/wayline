"""Process-level check of the managed Core, unprivileged and loopback-only.

Use the actual controller, graph, DNS worker and Mihomo stack. Compile a
disposable overlay for the identity, route and interface boundaries.
The managed production path has no fixture switch or injected descriptor.
"""
from contextlib import contextmanager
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


def fixture(work):
    source = Path(__file__).resolve().parents[2] / 'WaylineCore'
    replacements = {}
    for filename in ['run.go', 'dns_link.go', 'tun_session_darwin.go', 'tun_network_darwin.go']:
        path = source / filename
        code = path.read_text()
        if filename == 'run.go':
            code = replace_once(code, '/private/var/run/wl-', str(work / 'wl-'))
            code = replace_once(code, 'os.Getuid() != 0 || os.Geteuid() != 0', 'os.Getuid() == 0 || os.Geteuid() == 0')
            code = replace_once(code, 'managed != (os.Geteuid() == 0)', 'managed != (os.Getenv("WAYLINE_APP_PID") != "")')
            code = replace_once(code, 'ownedDirectory(dir, 0, 0700)', 'ownedDirectory(dir, uint32(os.Getuid()), 0700)')
        elif filename == 'dns_link.go':
            code = replace_once(code, 'supervised == nil && cred.Uid == 0', 'supervised == nil && cred.Uid == uint32(os.Getuid())')
        elif filename == 'tun_session_darwin.go':
            first = code.index('lock, err := lockNativeTUN()')
            end = code.index('func (d *dailyAttachment) checkPath()', first)
            code = code[:first] + '''pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
                if err != nil || pair[0] <= 2 { return "device" }
                dev, err := net.InterfaceByName("lo0")
                if err != nil { return "device" }
                d.exit = dev.Index
                dailyResolver.begin(resolver.DefaultResolver)
                opts := nativeTUNOptions()
                opts.Device, opts.FileDescriptor = "lo0", pair[0]
                opts.AutoRoute, opts.AutoDetectInterface, opts.RecvMsgX = false, false, false
                d.stack, err = sing_tun.New(opts, &d.ingress)
                if err != nil { return nativeListenerFailure(err) }
                d.fixtureSocket = pair[1]
                return ""
            }

            ''' + code[end:]
            code = replace_once(code, 'type dailyAttachment struct {', 'type dailyAttachment struct {\nfixtureSocket int')
            code = replace_once(code, 'if d.checkPath() != "" || d.ingress.probe.Load().check() != "" {',
                                'if !managedGrant(id) {')
            code = replace_once(code, 'func (d *dailyAttachment) close() string {',
                                'func (d *dailyAttachment) close() string {\nif d.fixtureSocket > 2 { defer unix.Close(d.fixtureSocket) }')
        else:
            code = replace_once(code, 'func readTUNNetwork(index int) (tunNetwork, error) {', '''
            func readTUNNetwork(index int) (tunNetwork, error) {
                if dev, err := net.InterfaceByName("lo0"); err == nil && index == dev.Index {
                    return tunNetwork{index:index, name:"lo0", addresses:[]netip.Prefix{netip.MustParsePrefix("127.0.0.1/8")}},nil
                }
            ''')
        if filename in ('run.go', 'dns_link.go'):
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
def launch(binary, mode, cwd, env, supervised=False):
    args = ['/usr/bin/sandbox-exec', '-p', run.SANDBOX, binary, mode]
    if supervised:
        # Real controller peer and DNS parent are outside the Core's parent.
        host = 'import subprocess,sys,os; p=subprocess.Popen(sys.argv[1:]); os.close(0); os.close(1); sys.exit(p.wait())'
        args = [sys.executable, '-I', '-c', host] + args
    with subprocess.Popen(args, cwd=cwd, env={**env, 'TMPDIR': str(cwd), 'HOME': str(cwd), 'PATH': str(cwd)},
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


def dns_query(child, op, version, expected):
    server = dict(ID='fixture', Enabled=True, Transport='TCP', Route='sample', Address=f'{HOST}:{run.lab.dns}')
    config = dict(Primary=['fixture'], Servers=[server], Plaintext=True, Cache=True, Capacity=16)
    request = dict(Op=op, Canary='canary.example.org', Config=config, Routes={'sample': 'Pick'}, Version=version)
    child.stdin.write(json.dumps(request).encode() + b'\n')
    child.stdin.flush()
    result = event(child)
    assert result['OK'], result.get('TUNFailure')
    query = struct.pack('!6H', 1, 256, 1, 0, 0, 0) + b'\x03app\x07example\x03org\0\0\1\0\1'
    with connect(result['Port']) as client:
        client.sendall(struct.pack('!H', len(query)) + query)
        reply = read(client, int.from_bytes(read(client, 2), 'big'))
        assert reply[-4:] == socket.inet_aton(expected), (op, 'unexpected DNS exit')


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


def exercise(binary, work, *, pooled):
    with Lab() as run.lab:
        with bind() as a, bind() as b, bind() as c:
            run.http, run.socks, run.mixed = map(port, (a, b, c))
        config = run.routed('NETWORK,TCP,Outer' if pooled else 'NETWORK,TCP,Pick')
        if pooled:
            # A full provider replacement still requires a restart. Changing
            # one member must update both the nested rule and the DNS outlet.
            config['proxy-providers'] = {'Pool': dict(type='inline', payload=config.pop('proxies')[:2])}
            config['proxy-groups'] = [
                {'name': 'Pick', 'type': 'select', 'use': ['Pool'],
                 'empty-fallback': 'REJECT', 'default-selected': 'A'},
                {'name': 'Outer', 'type': 'select', 'proxies': ['Pick'],
                 'empty-fallback': 'REJECT', 'default-selected': 'Pick'}]
        session = str(uuid.uuid4()).upper()
        root = work / ('wl-' + session)
        root.mkdir()
        root.chmod(0o711)
        private = root / 'private'
        private.mkdir()
        dns = work / ('dns-pool' if pooled else 'dns-simple')
        dns.mkdir()
        links = Path('/private/tmp/wld-' + session)
        links.mkdir()
        try:
            env = dict(WAYLINE_DNS_DIR=str(links))
            owner = dict(env, WAYLINE_APP_UID=str(os.getuid()), WAYLINE_APP_PID=str(os.getpid()))
            run.uds = root / 'core.sock'
            with launch(binary, 'run-managed-v1', private, owner, True) as proc:
                startup = ready(proc, config)
                assert startup['event'] == 'ready', startup.get('code')
                peer = os.readlink(root / 'peer')
                assert peer.split(':')[0] == str(os.getpid()) and int(peer.split(':')[1]) != proc.pid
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
                        ident = str(uuid.uuid4()).upper()
                        put('/wayline/tun', ident, 409)
                        os.symlink(ident, root / 'grant')
                        put('/wayline/tun', ident)
                        assert os.readlink(root / 'mounted') == ident
                        put('/wayline/tun/stop', str(uuid.uuid4()).upper(), 409)
                        actual = run.api('/configs')
                        assert actual['tun']['session'] == ident
                        assert actual['wayline-generation'] == before['wayline-generation']
                        assert (root / 'egress').is_socket() and not (links / 'egress').exists()
                        with launch(binary, 'dns-tun-v1', dns, dict(env, WAYLINE_TUN_SESSION=ident)) as worker:
                            dns_query(worker, 'start', actual['wayline-dns-version'], '192.0.2.11' if turn == 0 else '192.0.2.12')
                            if turn == 0:
                                run.api('/proxies/Pick', 'PUT', {'name': 'Missing'}, 400)
                                if pooled:
                                    run.reload(config, 409)
                                assert run.api('/configs') == actual
                                run.api('/proxies/Pick', 'PUT', {'name': 'B'}, 204)
                                changed = run.api('/configs')
                                assert changed['wayline-generation'] == 2 and changed['tun']['session'] == ident
                                assert changed['wayline-dns-version'] != actual['wayline-dns-version']
                                dns_query(worker, 'update', changed['wayline-dns-version'], '192.0.2.12')
                                with connect(run.mixed) as new:
                                    assert run.handshake(new, run.lab.target)
                                    check_tcp(new, 'B')
                            check_tcp(existing, 'A')
                            if turn == 0:
                                put('/wayline/tun/stop', ident)
                                (root / 'grant').unlink()
                            elif turn == 1:
                                (root / 'grant').unlink()
                            else:
                                worker.kill()
                                worker.wait(timeout=3)
                                wait_for(lambda: not (root / 'mounted').is_symlink())
                                (root / 'grant').unlink()
                            wait_for(lambda: not run.api('/configs')['tun']['enable'])
                            assert not (root / 'mounted').is_symlink()
                        for name in ['rule', 'node', 'direct', 'dns-ready']:
                            (links / name).unlink(missing_ok=True)
                        check_tcp(existing, 'A')
                        assert os.readlink(root / 'peer') == peer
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
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='wm.', dir='/private/tmp') as scratch:
        folder = Path(scratch)
        binary = fixture(folder)
        for pooled in (False, True):
            exercise(binary, folder, pooled=pooled)
    print('PASS managed Core, controller peer, DNS version, nested selection, TCP continuity, revoke, resolver and parent loss')
