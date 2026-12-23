"""Offline lab runner. Only fixed commands and synthetic event records."""
import json
import os
from pathlib import Path
import subprocess
import sys

os.umask(0o077)
os.chdir(Path(__file__).resolve().parent)
out = Path('../.build/phase2')
reports = Path('../Reports')
reports.mkdir(exist_ok=True)
mode = sys.argv[1:] or ['quick']
if mode not in (['quick'], ['long']):
    raise SystemExit('usage: python3 -I suite.py [quick|long]')

def run(*args, timeout=18):
    proc = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          timeout=timeout, stdin=subprocess.DEVNULL)
    if proc.returncode:
        raise SystemExit('lab command failed: ' + args[-1] + ' (raw output suppressed)')
    return proc.stdout

run('/usr/bin/sandbox-exec','-p','(version 1)(allow default)(deny network*)',str(out/'guard'),'deny')
run('./run-local','guard','allow')
checks = []
def add(binary, args, ids):
    raw = run('./run-local',binary,*args,timeout=390 if args==['refresh'] else 18)
    rows = [json.loads(line) for line in raw.splitlines() if line.startswith(b'{"Case":')]
    if [r['Case'] for r in rows] != ids:
        raise SystemExit('incomplete report for '+ids[0])
    for r in rows:
        print(r['Case'], 'PASS' if r['Pass'] else 'REVIEW',flush=True)
    checks.extend(rows)

if mode==['long']:
    add('refresh',['refresh'],['B17-'+s for s in 'start 0 1 5 30 60 299 301 360'.split()])
else:
    add('native',[],['A1','D01','D06-native'])
    ids=['A4','A5']+[f'B{i:02}' for i in [*range(1,16),19,20]]
    ids += [f'C{i:02}' for i in range(1,14)] + [f'OFF-C{i:02}' for i in range(1,13)]
    ids += ['D02','D03','D05','D06','D07']
    for case in ids:
        add('probe',[case],[case])
    for name in ['empty','failure']:
        add('refresh',[name],['B16-'+name])
    add('refresh',['reset'],['B17-reset'])
    add('refresh',['dead'],['B18'])

target = reports/('phase2-'+mode[0]+'.jsonl')
tmp = target.with_suffix('.tmp')
tmp.write_text(''.join(json.dumps(row,separators=(',',':'))+'\n' for row in checks))
tmp.replace(target)
print(sum(r['Pass'] for r in checks),'/',len(checks))
if not all(r['Pass'] for r in checks):
    raise SystemExit(1)
