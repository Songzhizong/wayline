import base64
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import service_library as lib


class ServicePipeline(unittest.TestCase):
    def setUp(self):
        self.definitions = [
            dict(id=key, name=key, category='ai', zh='示例', en='Example', aliases=[],
                 color='123abc', icon=key, source=key, add=[]) for key in ['alpha', 'beta', 'telegram']
        ]
        self.review = {
            'alpha': {'v2fly/alpha': dict(include=['domain:example.org'],
                                          ads=['full:ads.example.org:@ads,@telemetry'])},
            'beta': {'v2fly/beta': dict(include=['domain:example.net', 'full:a.example.net', 'full:b.example.net'],
                                        unsupported=['regexp:^test$'])},
            'telegram': {'v2fly/telegram': dict(include=['domain:example.com']),
                         'telegram/cidr': dict(include=['192.0.2.0/24'])}
        }
        self.sources = {source: [line for rows in decisions.values() for line in rows]
                        for mapping in self.review.values() for source, decisions in mapping.items()}
        self.previous = {}
        self.previous = self.build()
        self.previous['published'] = 1

    def build(self):
        self.report = dict(held={}, changed={})
        return lib.generate(self.definitions, self.review, self.sources, self.previous, self.report)

    def test_release_authentication_is_limited_to_github_metadata(self):
        with patch.object(lib.urllib.request, 'urlopen') as open_url:
            with patch.dict(lib.os.environ, GH_TOKEN='fixture'):
                lib.download(lib.V2FLY_RELEASE)
                request = open_url.call_args.args[0]
                self.assertEqual(request.get_header('Authorization'), 'Bearer fixture')
                redirect = lib.urllib.request.HTTPRedirectHandler().redirect_request(
                    request, None, 302, '', {}, 'https://example.org/asset')
                self.assertFalse(redirect.has_header('Authorization'))
                lib.download('https://example.org/asset')
                self.assertFalse(open_url.call_args.args[0].has_header('Authorization'))
            with patch.dict(lib.os.environ, clear=True):
                lib.download(lib.V2FLY_RELEASE)
                self.assertFalse(open_url.call_args.args[0].has_header('Authorization'))

    def test_yaml_schema(self):
        item = dict(name='sample', length=1, rules=['domain:example.org'])
        self.assertEqual(lib.parse(b'lists: [{name: sample, rules: ["domain:example.org"], length: 1}]'),
                         {'sample': item['rules']})
        for items in [[item, item], [dict(item, length=2)], [dict(item, rules=[1])]]:
            with self.assertRaises(ValueError):
                lib.parse(lib.encode(dict(lists=items)))

    def test_reproduce(self):
        for rows in self.sources.values():
            rows.reverse()
        self.sources['v2fly/alpha'][0] = 'full:ads.example.org:@telemetry,@ads'
        result = self.build()
        self.assertFalse(self.report['held'])
        self.assertFalse(self.report['changed'])
        self.assertEqual(self.report['coveredIgnored']['alpha'][0]['suffixes'], ['example.org'])
        self.assertEqual(result['entries'], self.previous['entries'])
        self.assertEqual(result['catalog'], self.previous['catalog'])

    def test_review_scope_and_isolation(self):
        self.sources['v2fly/alpha'].append('full:new.example.org')
        self.build()
        self.assertEqual(list(self.report['changed']), ['alpha'])
        self.assertFalse(self.report['held'])
        for raw in ['regexp:^test$:@cn', 'regexp:^test$x', 'keyword:new', 'domain:other.example.org',
                    'domain:cdn.example.net', 'unknown:example.net', 'domain:a.example.net']:
            self.sources['v2fly/beta'][-1] = raw
            result = self.build()
            self.assertIn(raw, self.report['held']['beta'])
            self.assertEqual(result['entries']['beta'], self.previous['entries']['beta'])
            self.assertIn('alpha', self.report['changed'])
        self.sources['v2fly/alpha'][1] = 'full:ads.example.org:@ads'
        self.sources['telegram/cidr'].append('192.0.0.0/8')
        del self.sources['v2fly/beta']
        self.build()
        self.assertEqual(set(self.report['held']), {'alpha', 'beta', 'telegram'})

    def test_review_uses_last_published_scope(self):
        self.sources['v2fly/alpha'] = ['full:trial.example.org']
        self.previous = self.build()
        self.assertFalse(self.report['held'])
        self.build()
        self.assertFalse(self.report['held'])
        for change in ['domain:trial.example.org', 'full:sibling.example.org']:
            self.sources['v2fly/alpha'] = [change]
            self.assertEqual(self.build()['entries'], self.previous['entries'])
            self.assertIn(change, self.report['held']['alpha'])
        self.review['alpha']['v2fly/alpha']['include'].append(change)
        self.build()
        self.assertFalse(self.report['held'])

    def test_cross_service_conflict_and_invalid_bundle(self):
        self.definitions[0]['add'].append('domain:example.net')
        result = self.build()
        self.assertIn('overlap', self.report['held']['alpha'])
        self.assertFalse(lib.overlaps(result['entries']))
        self.definitions.append(self.definitions[0])
        with self.assertRaises(ValueError):
            self.build()

    def test_scope_changes_and_reviewed_drop(self):
        self.sources['v2fly/beta'] = ['domain:example.net']
        self.build()
        change = self.report['held']['beta'].split()[-1]
        self.definitions[1]['approvedDrop'] = change
        self.build()
        self.assertIn('beta', self.report['changed'])
        self.assertNotIn('beta', self.report['held'])
        self.definitions.pop(1)
        self.assertNotIn('beta', self.build()['entries'])
        self.assertTrue(self.report['changed']['beta']['removed'])

    def test_signature_and_corruption(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            key = folder/'key'
            subprocess.run(['openssl', 'genpkey', '-algorithm', 'ED25519', '-out', str(key)], check=True)
            public = subprocess.check_output(['openssl', 'pkey', '-in', str(key), '-pubout', '-outform', 'DER'])
            (folder/'Routing-Keys.txt').write_bytes(base64.b64encode(public[-32:]))
            (folder/'services.json').write_bytes(lib.encode(self.previous))
            lib.publish(folder, key)
            with patch.object(lib, 'BUNDLE', folder):
                lib.verify(folder)
                (folder/(self.previous['revision'] + '.json')).write_bytes(b'{}')
                with self.assertRaises(ValueError):
                    lib.verify(folder)


if __name__ == '__main__':
    unittest.main()
