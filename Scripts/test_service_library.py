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

    def signed_release(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        folder = Path(temp.name)
        bundle = folder/'Routing'
        bundle.mkdir()
        key = folder/'key'
        subprocess.run(['openssl', 'genpkey', '-algorithm', 'ED25519', '-out', str(key)], check=True)
        public = subprocess.check_output(['openssl', 'pkey', '-in', str(key), '-pubout', '-outform', 'DER'])
        (bundle/'Routing-Keys.txt').write_bytes(base64.b64encode(public[-32:]))
        (bundle/'presets.json').write_bytes(lib.encode([dict(services=[dict(id='alpha')])]))
        (bundle/'services.json').write_bytes(lib.encode(self.previous))
        self.sources['v2fly/alpha'].append('full:new.example.org')
        package = dict(self.build(), published=2)
        (folder/'services.json').write_bytes(lib.encode(package))
        lib.publish(folder, key)
        return folder, bundle, folder/(package['revision'] + '.json')

    def test_signature_and_corruption(self):
        folder, bundle, package = self.signed_release()
        with patch.object(lib, 'BUNDLE', bundle):
            lib.verify(folder)
            self.assertEqual((folder/'current.json').read_bytes(), package.read_bytes())
            package.write_bytes(b'{}')
            with self.assertRaises(ValueError):
                lib.verify(folder)

    def test_release_uses_only_manifest_package_and_preserves_signed_bytes(self):
        folder, bundle, package = self.signed_release()
        for name in ['current.json', 'services.json', 'other.json']:
            (folder/name).write_bytes(b'{}')
        lib.verify(folder, bundle)
        self.assertEqual((bundle/'services.json').read_bytes(), package.read_bytes())
        self.assertNotEqual(package.read_bytes(), lib.encode(self.previous))
        self.assertEqual((folder/'current.json').read_bytes(), b'{}')

    def test_release_rejects_tampering_and_missing_inputs_before_replacement(self):
        folder, bundle, package = self.signed_release()
        envelope = folder/'manifest.json'
        for path, changed in [(package, package.read_bytes().replace(b'new.', b'old.')),
                              (envelope, lib.encode(dict(json.loads(envelope.read_bytes()),
                                                         signature=base64.b64encode(bytes(64)).decode()))),
                              (bundle/'Routing-Keys.txt', b''),
                              (bundle/'presets.json', lib.encode([dict(services=[dict(id='retired')])])),
                              (package, None), (envelope, None)]:
            with self.subTest(file=path.name):
                original = path.read_bytes()
                if changed is None:
                    path.unlink()
                else:
                    path.write_bytes(changed)
                with self.assertRaises((ValueError, FileNotFoundError)):
                    lib.verify(folder, bundle)
                self.assertEqual((bundle/'services.json').read_bytes(), lib.encode(self.previous))
                path.write_bytes(original)

    def test_release_rejects_rollback_and_unsupported_signed_format(self):
        folder, bundle, package = self.signed_release()
        target = bundle/'services.json'
        target.write_bytes(lib.encode(dict(self.previous, published=3)))
        with self.assertRaisesRegex(ValueError, 'predates'):
            lib.verify(folder, bundle)
        envelope = json.loads((folder/'manifest.json').read_bytes())
        payload = json.loads(base64.b64decode(envelope['payload']))
        for change in [dict(version=2), dict(length=4194305), dict(file='../other.json')]:
            data = lib.encode(dict(payload, **change))
            signed = lib.encode(dict(payload=base64.b64encode(data).decode(),
                                     signature=base64.b64encode(lib.sign(data, folder/'key')).decode()))
            with self.assertRaisesRegex(ValueError, 'unsupported'):
                lib.verified_manifest(signed, bundle)


if __name__ == '__main__':
    unittest.main()
