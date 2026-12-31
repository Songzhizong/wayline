"""Generate a complete, reviewed Wayline service release. No application signing keys."""
import argparse
import base64
import copy
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import urllib.request
import uuid


ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / "Configuration/Services"
BUNDLE = ROOT / "Wayline/Resources/Routing"
V2FLY_RELEASE = 'https://api.github.com/repos/v2fly/domain-list-community/releases/latest'
CATEGORIES = ["ai", "media", "social", "developer", "games", "productivity"]


def encode(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False) + '\n').encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def download(url):
    request = urllib.request.Request(url)
    # Only authenticate the fixed API request, never redirects or asset URLs.
    if url == V2FLY_RELEASE and (token := os.environ.get('GH_TOKEN')):
        request.add_unredirected_header('Authorization', 'Bearer ' + token)
    with urllib.request.urlopen(request, timeout=90) as response:
        return response.read()


def parse(data):
    import yaml
    document = yaml.load(data, Loader=getattr(yaml, 'CSafeLoader', yaml.SafeLoader))
    if not isinstance(document, dict) or not isinstance(document.get('lists'), list):
        raise ValueError('unexpected release format')
    result = {}
    for item in document['lists']:
        name, rules = item['name'], item['rules']
        if (not isinstance(name, str) or not name or name in result or not isinstance(rules, list)
                or len(rules) != item['length'] or not all(isinstance(row, str) for row in rules)):
            raise ValueError(name)
        result[name] = rules
    return result


def normalized(row):
    value, marker, attributes = row.partition(':@')
    return value + marker + ',@'.join(sorted(set(attributes.split(',@'))))


class PendingReview(ValueError):
    def __init__(self, rows):
        self.rows = rows
        super().__init__(', '.join(rows))


def promotional(row):
    flags = row.partition(':@')[2].split(',@')
    return bool({'ads', 'telemetry'}.intersection(flags))


def extract(lines, decisions, previous=(), network=False, automatic=None):
    # Scope approvals to this service, source, category, type and all attributes.
    include = set(map(normalized, decisions['include']))
    ignored = {normalized(item) for reason, rows in decisions.items() if reason != 'include' for item in rows}
    reviewed_hosts = {row.partition(':')[2].partition(':@')[0] for row in include | ignored}
    if ignored & include:
        raise ValueError('contradictory decisions')
    approved = [item[7:] for item in include if item.startswith('domain:') and ':@' not in item]
    prior = {('full:' if r['type'] == 'domain' else 'domain:') + r['value']
             for r in previous if r['type'] in ('domain', 'domainSuffix')}
    suffixes = {r['value'] for r in previous if r['type'] == 'domainSuffix'}
    accepted, pending = set(), []
    present = set(map(normalized, lines))
    retained = {r.split(':')[1] for r in present & include if r.startswith('domain:')} & suffixes
    for raw in sorted(present):
        if raw in ignored:
            continue
        kind, _, host = raw.partition(':')
        bare = host.partition(':@')[0]
        # After automatic narrowing, restoring the suffix requires explicit
        # review of both forms, even if the original suffix is still on file.
        if (kind == 'domain' and raw in include and 'full:' + bare in prior
                and bare not in suffixes and 'full:' + host not in include):
            pending.append(raw)
            continue
        if raw not in include:
            # Require the same attributes and a previously effective, approved suffix.
            if (not network and kind == 'full' and 'domain:' + host in include
                    and ('domain:' + bare in prior or 'full:' + bare in prior)):
                accepted.add(raw)
                if automatic is not None and bare in suffixes:
                    automatic.append(dict(action='narrow', row=raw))
                continue
            if (not network and kind in ('full', 'domain') and promotional(raw)
                    and any(bare.endswith('.' + base) for base in retained)):
                address(raw)
                if automatic is not None:
                    automatic.append(dict(action='covered', row=raw))
                continue
            ordinary = (not network and kind in ('domain', 'full') and ':' not in host
                        and any(host.endswith('.' + base) for base in approved)
                        and (raw in prior or any(host.endswith('.' + base) for base in suffixes))
                        and not (kind == 'domain' and 'full:' + host in prior and raw not in prior)
                        and host not in reviewed_hosts
                        and not re.search(r'(^|[.-])(cdn|cloudfront|edge|akamai)', host))
            if not ordinary:
                pending.append(raw)
                continue
        accepted.add(raw)
    if pending:
        raise PendingReview(pending)
    return accepted


def address(raw):
    if raw.startswith(('full:', 'domain:')):
        kind, host = raw.split(':', 1)
        host = host.split(':@')[0].lower()
        if len(host) > 253 or '.' not in host or not all(
                re.fullmatch('[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?', label) for label in host.split('.')):
            raise ValueError(raw)
        return ('domain' if kind == 'full' else 'domainSuffix', host)
    if '/' in raw:
        return ('cidr', str(ipaddress.ip_network(raw)))
    return ('ip', str(ipaddress.ip_address(raw)))


def overlaps(entries):
    hosts, nets = [], []
    for key, rows in entries.items():
        if not rows:
            raise ValueError(key)
        for row in rows:
            kind, value = row['type'], row['value']
            if kind in ('domain', 'domainSuffix'):
                if address(('full:' if kind == 'domain' else 'domain:') + value) != (kind, value):
                    raise ValueError(value)
                hosts.append((key, value, kind == 'domainSuffix'))
            else:
                if address(value) != (kind, value):
                    raise ValueError(value)
                nets.append((key, ipaddress.ip_network(value)))
    issues = []
    for a, x, suffix in hosts:
        for b, y, _ in hosts:
            if a != b and (x == y or suffix and y.endswith('.' + x)):
                if (a, x, b, y) != ('x', 'x.com', 'grok', 'grok.x.com'):
                    issues.append((a, b, x, y))
    for a, x in nets:
        for b, y in nets:
            if a != b and x.version == y.version and x.overlaps(y):
                issues.append((a, b, str(x), str(y)))
    return issues


def generate(definitions, review, sources, previous, report):
    entries, catalog = {}, {}
    report['pending'], report['automatic'] = {}, {}
    old = previous.get('entries', {})
    metadata = {item['id']: item for item in previous.get('catalog', [])}
    seen = set()
    required = {'github': 'github.com', 'npm': 'npmjs.org', 'github-copilot': 'githubcopilot.com',
                'openai': 'openai.com', 'google-ai': 'gemini.google.com', 'claude': 'claude.ai'}

    def retain(key, reason):
        report['held'][key] = reason
        report['automatic'].pop(key, None)
        if key in old:
            entries[key], catalog[key] = old[key], metadata[key]
        else:
            entries.pop(key, None)
            catalog.pop(key, None)

    for definition in definitions:
        item = definition.copy()
        key = item['id']
        source = 'v2fly/' + item.pop('source')
        extra = item.pop('add')
        approved_drop = item.pop('approvedDrop', None)
        if not re.fullmatch('[a-z0-9-]+', key) or key in seen or item['category'] not in CATEGORIES:
            raise ValueError(key)
        seen.add(key)
        try:
            if (not all(isinstance(item[field], str) and item[field].strip() for field in ('name', 'zh', 'en'))
                    or not re.fullmatch('[a-z0-9-]+', item['icon'])
                    or not re.fullmatch('[a-fA-F0-9]{6}', item['color'])
                    or not isinstance(item['aliases'], list) or not all(isinstance(a, str) for a in item['aliases'])):
                raise ValueError('invalid metadata')
            automatic, pending, raw = [], {}, set()
            inputs = [source, 'telegram/cidr'] if key == 'telegram' else [source]
            for origin in inputs:
                try:
                    raw |= extract(sources[origin], review[key][origin], old.get(key, []),
                                   network=origin == 'telegram/cidr', automatic=automatic)
                except PendingReview as error:
                    pending[origin] = error.rows
            if pending:
                report['pending'][key] = pending
                retain(key, ' | '.join(f"{origin}: unreviewed scope or attributes: {', '.join(rows)}"
                                       for origin, rows in pending.items()))
                continue
            rows = sorted(set(map(address, raw | set(extra))))
            candidate = [dict(type=k, value=v) for k, v in rows]
            if not rows or key in required and not any(value == required[key] for _, value in rows):
                raise ValueError('empty or missing core host')
            if len(rows) < len(old.get(key, [])) * .75:
                change = digest(encode([old[key], candidate]))
                if change != approved_drop:
                    raise ValueError('more than 25% removed, review approvedDrop ' + change)
            entries[key] = candidate
            catalog[key] = item
            if automatic:
                report['automatic'][key] = automatic
        except (ValueError, KeyError) as error:
            retain(key, f'{source}: {error}')
    for a, b, x, y in overlaps(entries):
        for key in [a, b]:
            if entries.get(key) != old.get(key):
                retain(key, f'overlap {a}/{b}: {x}, {y}')
    if not entries or overlaps(entries):
        raise ValueError('inconsistent combined package')
    # Ignoring an upstream row does not subtract it from a retained suffix.
    report['coveredIgnored'] = {}
    for key, rows in entries.items():
        parents = [row['value'] for row in rows if row['type'] == 'domainSuffix']
        for source, decisions in review[key].items():
            present = set(map(normalized, sources.get(source, [])))
            for reason, ignored in decisions.items():
                if reason == 'include':
                    continue
                for row in ignored:
                    if not row.startswith(('full:', 'domain:')) or normalized(row) not in present:
                        continue
                    host = row.partition(':')[2].partition(':@')[0]
                    covering = [p for p in parents if host == p or host.endswith('.' + p)]
                    if covering:
                        report['coveredIgnored'].setdefault(key, []).append(
                            dict(source=source, reason=reason, row=row, suffixes=covering))
    for key in sorted(set(entries) | set(old)):
        def terms(mapping):
            return {r['type'] + ':' + r['value'] for r in mapping.get(key, [])}
        before, after = terms(old), terms(entries)
        if before != after or metadata.get(key) != catalog.get(key):
            report['changed'][key] = dict(added=sorted(after-before), removed=sorted(before-after),
                                          sources=list(review.get(key, {})),
                                          manual=next((d['add'] for d in definitions if d['id'] == key), []))
    body = dict(version=1, entries=entries, catalog=[catalog[d['id']] for d in definitions if d['id'] in catalog])
    body['revision'] = str(uuid.UUID(hex=digest(encode(body))[:32]))
    return body


def sign(body, key):
    with tempfile.TemporaryDirectory() as temp:
        payload = Path(temp) / 'payload'
        payload.write_bytes(body)
        return subprocess.check_output(['openssl', 'pkeyutl', '-sign', '-rawin', '-inkey', str(key), '-in', str(payload)])


def propose(definitions, review, sources, previous, report):
    """Simulate recommendations separately. Never sign or publish this output."""
    proposed = copy.deepcopy(review)
    for key, item in report['pending'].items():
        for origin, rows in item.items():
            decisions = proposed[key][origin]
            for row in rows:
                if row.startswith(('regexp:', 'keyword:')):
                    reason = 'unsupported match type'
                elif promotional(row):
                    reason = 'advertising or telemetry'
                elif row.startswith(('domain:', 'full:')) or origin == 'telegram/cidr':
                    reason = 'include'
                else:
                    continue
                if reason == 'include' and row in decisions['include']:
                    row = 'full:' + row.removeprefix('domain:')
                if row not in decisions.setdefault(reason, []):
                    decisions[reason].append(row)

        # Check against effective data before combining recommendations. A
        # conflicting new domain must not discard another service's valid PR.
        trial = dict(held={}, changed={})
        generate(definitions, {**review, key: proposed[key]}, sources, previous, trial)
        if key in trial['held'] or trial['held'].keys() - report['held'].keys():
            proposed[key] = review[key]

    # Two individually valid additions can still overlap each other.
    if proposed != review:
        trial = dict(held={}, changed={})
        generate(definitions, proposed, sources, previous, trial)
        for key in trial['held']:
            proposed[key] = review[key]
        if proposed != review:
            report['suggested'] = {k: trial['changed'].get(k, {}) for k in sorted(proposed)
                                   if proposed[k] != review[k]}
            return proposed


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--inputs', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--verify', type=Path)
    parser.add_argument('--fetch-release', type=Path)
    parser.add_argument('--bundle', type=Path, help='install verified data in a build copy of Routing')
    parser.add_argument('--first', action='store_true')
    parser.add_argument('--previous', type=Path)
    parser.add_argument('--sign', type=Path)
    args = parser.parse_args()
    if args.fetch_release:
        return fetch_release(args.fetch_release)
    if args.verify:
        return verify(args.verify, args.bundle)
    out = args.output
    if args.sign:
        return publish(out, args.sign)
    out.mkdir(exist_ok=True, parents=True)
    if (out/'services.json').exists() or (out/'manifest.json').exists():
        raise ValueError('use an empty staging directory')
    release = json.loads((args.inputs/'latest').read_bytes() if args.inputs else download(V2FLY_RELEASE))
    asset = next(a for a in release['assets'] if a['name'] == 'dlc.dat_plain.yml')
    data = (args.inputs/'dlc').read_bytes() if args.inputs else download(asset['browser_download_url'])
    if 'sha256:' + digest(data) != asset['digest']:
        raise ValueError('release digest mismatch')
    sources = {'v2fly/' + name: rows for name, rows in parse(data).items()}
    report = dict(v2fly=release['tag_name'], sha256=digest(data), held={}, changed={})
    try:
        cidr = (args.inputs/'cidr').read_bytes() if args.inputs else download('https://core.telegram.org/resources/cidr.txt')
        report['telegram'] = digest(cidr)
        sources['telegram/cidr'] = cidr.decode().split()
    except OSError:
        report['telegram'] = 'unavailable'
    if args.first:
        args.previous = BUNDLE/'services.json'
    previous = json.loads(args.previous.read_bytes()) if args.previous else {}
    definitions = json.loads((CONFIG/'definitions.json').read_bytes())
    review = json.loads((CONFIG/'review.json').read_bytes())
    result = generate(definitions, review, sources, previous, report)
    if report['pending']:
        suggestion = propose(definitions, review, sources, previous, report)
        if suggestion:
            (out/'review.json').write_text(json.dumps(suggestion, ensure_ascii=False, indent=2) + '\n')
    (out/'report.json').write_text(json.dumps(report, indent=2) + '\n')
    if all(previous.get(field) == result[field] for field in ('catalog', 'entries')):
        if not args.first:
            return
        (out/'services.json').write_bytes(encode(previous))
        return
    # Retrying after a failed manifest switch must not overwrite a staged package.
    result['published'] = int(time.time())
    result['origins'] = {k: report[k] for k in ('v2fly', 'sha256', 'telegram')}
    result['revision'] = str(uuid.UUID(hex=digest(encode(result))[:32]))
    (out/'services.json').write_bytes(encode(result))


def verified_manifest(data, bundle):
    if len(data) > 16384:
        raise ValueError('oversized service manifest')
    envelope = json.loads(data)
    payload = base64.b64decode(envelope['payload'], validate=True)
    signature = base64.b64decode(envelope['signature'], validate=True)
    keys = (bundle/'Routing-Keys.txt').read_text().splitlines()
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp)
        (path/'sig').write_bytes(signature)
        (path/'body').write_bytes(payload)
        for key in keys:
            if key.startswith('#') or not key:
                continue
            raw = base64.b64decode(key, validate=True)
            if len(raw) != 32:
                raise ValueError('invalid public key length')
            (path/'key.der').write_bytes(bytes.fromhex('302a300506032b6570032100') + raw)
            cmd = ['openssl', 'pkeyutl', '-verify', '-rawin', '-pubin', '-keyform', 'DER',
                   '-inkey', str(path/'key.der'), '-sigfile', str(path/'sig'), '-in', str(path/'body')]
            if subprocess.run(cmd, capture_output=True).returncode == 0:
                break
        else:
            raise ValueError('untrusted service signing key')
    manifest = json.loads(payload)
    name = str(uuid.UUID(manifest['revision'])) + '.json'
    if (manifest['version'] != 1 or manifest['file'] != name or manifest['published'] <= 0
            or not 1 <= manifest['length'] <= 4194304):
        raise ValueError('unsupported service manifest')
    return manifest


def verified_body(manifest, data):
    if manifest['length'] != len(data) or manifest['sha256'] != digest(data):
        raise ValueError('invalid published package')
    body = json.loads(data)
    if any(body[k] != manifest[k] for k in ('revision', 'published', 'version')):
        raise ValueError('inconsistent service metadata')
    return body


def fetch_release(folder):
    # Pin one tree without checking out historical packages or trusting branch files as paths.
    subprocess.run(['git', 'clone', '--quiet', '--no-checkout', '--filter=blob:none', '--depth=1',
                    '--branch', 'service-data', '--no-tags', 'https://github.com/Songzhizong/wayline.git',
                    str(folder)], check=True, timeout=120)

    def git(*args):
        return subprocess.check_output(['git', '-C', str(folder), *args], timeout=90)

    commit = git('rev-parse', '--verify', 'refs/remotes/origin/service-data').decode().strip()
    envelope = git('show', commit + ':manifest.json')
    manifest = verified_manifest(envelope, BUNDLE)
    data = git('show', commit + ':' + manifest['file'])
    verified_body(manifest, data)
    (folder/manifest['file']).write_bytes(data)
    (folder/'manifest.json').write_bytes(envelope)
    print(f"service-data {commit} · {manifest['revision']} · SHA-256 {manifest['sha256']}")


def verify(folder, bundle=None):
    manifest = verified_manifest((folder/'manifest.json').read_bytes(), bundle or BUNDLE)
    data = (folder/manifest['file']).read_bytes()
    body = verified_body(manifest, data)
    if bundle is None:
        (folder/'current.json').write_bytes(data)
        return
    target = bundle/'services.json'
    if body['published'] < json.loads(target.read_bytes())['published']:
        raise ValueError('published service data predates the bundled snapshot')
    presets = json.loads((bundle/'presets.json').read_bytes())
    required = {item['id'] for group in presets for item in group['services']}
    if not required.issubset(body['entries']):
        raise ValueError('missing service required by a preset')
    target.write_bytes(data)


def publish(out, key):
    data = (out/'services.json').read_bytes()
    result = json.loads(data)
    if len(data) > 4194304 or overlaps(result['entries']):
        raise ValueError('invalid candidate')
    name = result['revision'] + '.json'
    (out/name).write_bytes(data)
    manifest = encode(dict(version=1, revision=result['revision'], published=result['published'],
                           file=name, length=len(data), sha256=digest(data)))
    def b64(value):
        return base64.b64encode(value).decode()
    (out/'manifest.json').write_bytes(encode(dict(payload=b64(manifest), signature=b64(sign(manifest, key)))))


if __name__ == '__main__':
    main()
