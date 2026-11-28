import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import unittest
import zlib
from http.server import ThreadingHTTPServer
from urllib.error import HTTPError
from urllib.request import Request, urlopen

spec = importlib.util.spec_from_file_location('server', Path(__file__).with_name('openmw-content-server.py'))
server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(server)


class ContentServerTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.data = self.root / 'Data Files'
        self.data.mkdir()
        for name in server.VANILLA:
            (self.data / name).write_bytes(b'0123456789')
        (self.data / 'Loose mod.esp').write_bytes(b'loose')
        (self.data / 'Textures').mkdir()
        (self.data / 'Textures' / 'large.dds').write_bytes(b'texture data ' * 4096)
        (self.data / 'empty.txt').write_bytes(b'')
        (self.data / '.secret').write_text('private')
        self.mod = self.root / 'Mod'
        self.mod.mkdir()
        (self.mod / 'test.omwaddon').write_bytes(b'mod')
        self.cfg = self.root / 'openmw.cfg'
        self.cfg.write_text(f'data="{self.data}"\ndata="{self.mod}"\ncontent=Morrowind.esm\ncontent=test.omwaddon\nstart=Somewhere\n')
        self.bundles = self.root / 'bundles'
        self.profiles = server.catalogs(self.data, self.cfg, None, self.root / 'cache.json', self.bundles)
        self.http = ThreadingHTTPServer(('127.0.0.1', 0), server.handler(self.profiles))
        self.thread = threading.Thread(target=self.http.serve_forever, daemon=True)
        self.thread.start()
        self.url = f'http://127.0.0.1:{self.http.server_port}'

    def tearDown(self):
        self.http.shutdown()
        self.http.server_close()
        self.thread.join()
        self.temp.cleanup()

    def test_profiles_preserve_content_order_and_isolate_config(self):
        with urlopen(self.url + '/profiles.json') as result:
            profiles = json.load(result)['profiles']
        self.assertEqual([p['id'] for p in profiles], ['vanilla', 'modded'])
        vanilla = self.profiles['vanilla'][1].decode()
        modded = self.profiles['modded'][1].decode()
        self.assertNotIn('content=Loose mod.esp', vanilla)
        self.assertIn('content=Bloodmoon.esm', vanilla)
        self.assertIn('Data/001', modded)
        self.assertLess(modded.index('content=Morrowind.esm'), modded.index('content=test.omwaddon'))
        self.assertNotIn(str(self.root), modded)
        self.assertNotIn('start=', modded)
        self.assertIn('replace=data-local', modded)

    def test_only_published_files_are_served(self):
        for path in ['/profiles/vanilla/files/../../openmw.cfg', '/profiles/vanilla/files/Data/000/.secret', '/files/openmw.cfg']:
            with self.assertRaises(HTTPError) as result:
                urlopen(self.url + path)
            self.assertEqual(result.exception.code, 404)
            result.exception.close()

    def test_range_and_hash(self):
        path = '/profiles/vanilla/files/Data/000/Morrowind.esm'
        with urlopen(Request(self.url + path, headers={'Range': 'bytes=2-5'})) as result:
            self.assertEqual(result.status, 206)
            self.assertEqual(result.read(), b'2345')
            self.assertEqual(result.headers['Content-Range'], 'bytes 2-5/10')
        with urlopen(self.url + '/profiles/vanilla/manifest.json') as result:
            manifest = json.load(result)
        entry = next(e for e in manifest['files'] if e['path'].endswith('/Morrowind.esm'))
        self.assertEqual(entry['sha256'], server.digest(self.data / 'Morrowind.esm'))

    def test_source_change_rejected(self):
        (self.data / 'Morrowind.esm').write_bytes(b'changed')
        with self.assertRaises(HTTPError) as result:
            urlopen(self.url + '/profiles/vanilla/files/Data/000/Morrowind.esm')
        self.assertEqual(result.exception.code, 409)
        result.exception.close()

    def test_symlinks_are_not_published(self):
        (self.data / 'link').symlink_to(self.cfg)
        profiles = server.catalogs(self.data, self.cfg, None, self.root / 'cache.json')
        self.assertFalse(any(e['path'].endswith('/link') for e in profiles['vanilla'][0]['files']))

    def fetch(self, path, **headers):
        with urlopen(Request(self.url + path, headers=headers)) as result:
            return result.status, result.read()

    def extract(self, manifest, bundle, start=0):
        files = {}
        for entry in manifest['files'][start:]:
            offset = entry['offset'] - manifest['files'][start]['offset']
            member = bundle[offset:offset + entry['stored']]
            if entry['encoding'] == 'deflate':
                decoder = zlib.decompressobj(-15)
                content = decoder.decompress(member) + decoder.flush()
                self.assertTrue(decoder.eof)
                self.assertEqual(decoder.unused_data, b'')
            else:
                self.assertEqual(entry['encoding'], 'store')
                content = member
            self.assertEqual(len(content), entry['size'])
            self.assertEqual(server.hashlib.sha256(content).hexdigest(), entry['sha256'])
            files[entry['path']] = content
        return files

    def test_vanilla_bundle_contains_every_file(self):
        manifest = json.loads(self.fetch('/profiles/vanilla/manifest.json')[1])
        status, bundle = self.fetch('/profiles/vanilla/bundle')
        self.assertEqual(status, 200)
        self.assertEqual(manifest['bundle'], dict(format=server.BUNDLE_FORMAT, size=len(bundle)))
        end = 0
        for entry in manifest['files']:
            self.assertEqual(entry['offset'], end)
            end += entry['stored']
        self.assertEqual(end, len(bundle))
        files = self.extract(manifest, bundle)
        self.assertEqual(len(files), len(manifest['files']))
        self.assertEqual(files['Data/000/Textures/large.dds'], b'texture data ' * 4096)
        encodings = {e['path']: e['encoding'] for e in manifest['files']}
        self.assertEqual(encodings['Data/000/Textures/large.dds'], 'deflate')
        self.assertEqual(encodings['Data/000/Morrowind.esm'], 'store')
        with urlopen(self.url + '/profiles.json') as result:
            listed = {p['id']: p for p in json.load(result)['profiles']}
        self.assertEqual(listed['vanilla']['download'], len(bundle))
        self.assertNotIn('download', listed['modded'])
        with self.assertRaises(HTTPError) as result:
            urlopen(self.url + '/profiles/modded/bundle')
        self.assertEqual(result.exception.code, 404)
        result.exception.close()

    def test_bundle_resumes_from_any_member(self):
        manifest = json.loads(self.fetch('/profiles/vanilla/manifest.json')[1])
        start = len(manifest['files']) // 2
        status, rest = self.fetch('/profiles/vanilla/bundle', Range=f'bytes={manifest["files"][start]["offset"]}-')
        self.assertEqual(status, 206)
        self.assertEqual(len(self.extract(manifest, rest, start)), len(manifest['files']) - start)

    def test_bundle_is_reused_until_content_changes(self):
        bundle = next(self.bundles.glob('vanilla-*.bundle'))
        built = bundle.stat().st_mtime_ns
        again = server.catalogs(self.data, self.cfg, None, self.root / 'cache.json', self.bundles)
        self.assertEqual(again['vanilla'][3][0], bundle)
        self.assertEqual(bundle.stat().st_mtime_ns, built)
        (self.data / 'Tribunal.esm').write_bytes(b'patched')
        changed = server.catalogs(self.data, self.cfg, None, self.root / 'cache.json', self.bundles)
        self.assertNotEqual(changed['vanilla'][3][0], bundle)
        self.assertEqual(list(self.bundles.glob('vanilla-*.bundle')), [changed['vanilla'][3][0]])

    def test_revision_changes_with_configuration(self):
        revision = self.profiles['modded'][0]['revision']
        with self.cfg.open('a') as output:
            output.write('fallback=Test,1\n')
        profiles = server.catalogs(self.data, self.cfg, None, self.root / 'cache.json')
        self.assertNotEqual(revision, profiles['modded'][0]['revision'])


if __name__ == '__main__':
    unittest.main()
