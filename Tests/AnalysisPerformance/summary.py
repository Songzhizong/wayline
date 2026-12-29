"""Summarize validated rows only. Discard a whole round if any mode failed."""
from collections import defaultdict
import argparse
import csv
import json
import statistics
import sys
from pathlib import Path


def summarize(files):
    intervals = {}
    required = {}
    development = {}
    passed = set()
    rejected = set()
    for filename in files:
        for line in Path(filename).read_text().splitlines():
            row = json.loads(line)
            if 'matrix' in row:
                if row['quick']:
                    raise ValueError("smoke tests cannot be used for acceptance")
                case = row['matrix']
                brief = row.get('development', False)
                if development.setdefault(case, brief) != brief:
                    raise ValueError("cannot mix short and full measurements for a case")
                required[filename, case] = row['modes']
            if 'failed' in row:
                rejected.add((filename, row['failed']))
            if 'tag' not in row or 'mode' not in row:
                continue
            key = (filename, row['tag'], row['mode'])
            if row.get('ok'):
                passed.add(key)
            if 'samples' in row and not row['tag'].endswith('.warm'):
                if key in intervals:
                    raise ValueError("duplicate round")
                intervals[key] = row
    groups = defaultdict(lambda: defaultdict(list))
    for (filename, tag, mode), row in intervals.items():
        test = tag.removesuffix('.commit')
        modes = required[filename, test.split('.')[0]]
        if (filename, test) in rejected or any((filename, test, m) not in passed for m in modes):
            continue
        groups[row['case']][mode].append(row)
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(['case','mode','ref','n','cpu','rss','peak','physical','physicalPeak',
                  'p95ms','p99ms','MiBps','cpuDelta','rssDelta','p95Delta','throughputLossPct','status'])
    for case, modes in groups.items():
        for mode, rows in modes.items():
            ref = 'before' if mode == 'off' and 'before' in modes else 'off'
            if mode == 'before' or ref not in modes:
                ref = mode
            def value(k, scope=mode):
                return statistics.median(x[k] for x in modes[scope])
            def delta(k):
                return value(k) - value(k, ref)
            loss = 100*(1-value('mibps')/value('mibps', ref)) if case == 'speed' else 0
            if mode == 'off':
                cpu, rss = .1, 2
            else:
                cpu, rss = {'idle':(.1,5), '100':(2,30), 'long':(2,30), 'commit':(2,30)}.get(case,(.5,15))
            errors = []
            if ref == mode:
                errors.append('control')
            if development.get(case) or min(len(rows), len(modes[ref])) < (4 if case == 'speed' else 3):
                errors.append('partial')
            if case == 'speed':
                if loss > 3:
                    errors.append('throughput')
            else:
                if delta('cpu') > cpu:
                    errors.append('cpu')
                if delta('rss') > rss:
                    errors.append('rss')
                if delta('p95') > max(.1,.1*value('p95',ref)):
                    errors.append('p95')
            numbers = [value('cpu'),value('rss'),max(x['peak'] for x in rows),value('physical'),
                       max(x['physical_peak'] for x in rows),value('p95'),value('p99'),value('mibps'),
                       delta('cpu'),delta('rss'),delta('p95'),loss]
            out.writerow([case,mode,ref,len(rows),*[round(n,4) for n in numbers],'+'.join(errors) or 'pass'])


def readings(files):
    """Export per-interval observations, including warmups and superseded runs."""
    fields = ("tag mode case seconds elapsed cpu rss peak physical physical_peak writes "
              "wakeups energy_nj connections transfers bytes mibps p95 p99").split()
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["run", *fields, "accounted"])
    for filename in files:
        path = Path(filename)
        rows = [json.loads(line) for line in path.read_text().splitlines()]
        checks = {(r["tag"], r["mode"]): r["ok"] for r in rows if "ok" in r}
        for row in rows:
            if "samples" not in row:
                continue
            check = checks.get((row["tag"].removesuffix(".commit"), row["mode"]), "")
            values = [round(row[k], 5) if isinstance(row[k], float) else row[k] for k in fields]
            out.writerow([path.stem, *values, check])


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--readings", action="store_true")
    parser.add_argument("files", nargs="+")
    args = parser.parse_args()
    (readings if args.readings else summarize)(args.files)
