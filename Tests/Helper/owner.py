"""Read-only signed process ownership checks in the existing loopback fixture."""
from pathlib import Path
import socket
import secrets
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Runtime'))
import run

run.binary = Path(sys.argv[1]).resolve(strict=True)
with run.bind() as h, run.bind() as s, run.bind() as m:
    run.http, run.socks, run.mixed = map(run.port, (h, s, m))
    command = [sys.argv[2], *map(str, (run.http, run.mixed, run.socks))]
    assert subprocess.run(command).returncode == 1
with run.core(run.config()):
    subprocess.run(command, check=True)
assert subprocess.run(command).returncode == 1
print('PASS signed loopback listener ownership and closed-port rejection')

# Permit wildcard binding only for this isolated child. Keep outbound traffic
# confined to the fixture and require a fresh password for every test run.
run.SANDBOX += '\n(allow network-bind (local ip "*:*"))'
password = secrets.token_hex(16)
shared = {**run.config(), 'allow-lan': True, 'bind-address': '*',
          'authentication': ['test:' + password]}
with run.Lab() as run.lab:
    run.target = run.lab.target
    with run.core(shared):
        state = run.api('/configs')
        assert state['allow-lan'] and state['bind-address'] == '*'
        subprocess.run(command, check=True)
        for number, http in ((run.http, True), (run.socks, False), (run.mixed, True), (run.mixed, False)):
            run.probe('', listener=number, http_connect=http)
        assert state['wayline-udp']
        for number in (run.socks, run.mixed):
            with run.bind(socket.SOCK_DGRAM) as client:
                run.send_packet(client, number, run.target, True)
assert subprocess.run(command).returncode == 1
print('PASS signed wildcard listener ownership and loopback TCP/UDP with LAN authentication')
