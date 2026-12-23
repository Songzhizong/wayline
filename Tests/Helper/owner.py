"""Read-only signed process ownership checks in the existing loopback fixture."""
from pathlib import Path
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
