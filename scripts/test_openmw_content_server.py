import importlib.util
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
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
        # Larger than a prefetched member, so it is compressed while streaming.
        (self.mod / 'big.bsa').write_bytes(os.urandom(64 * 1024) * 160)
        self.cfg = self.root / 'openmw.cfg'
        self.cfg.write_text(f'data="{self.data}"\ndata="{self.mod}"\ncontent=Morrowind.esm\ncontent=test.omwaddon\nstart=Somewhere\n')
        self.pool = ThreadPoolExecutor(max_workers=4)
        self.measured = 0
        original = server.measure_member

        def counting(path):
            self.measured += 1
            return original(path)

        server.measure_member = counting
        self.addCleanup(setattr, server, 'measure_member', original)
        self.catalog = server.Catalog(self.build)
        self.profiles = self.catalog.current()[0]
        self.http = ThreadingHTTPServer(('127.0.0.1', 0), server.handler(self.catalog, self.pool))
        self.thread = threading.Thread(target=self.http.serve_forever, daemon=True)
        self.thread.start()
        self.url = f'http://127.0.0.1:{self.http.server_port}'

    def build(self):
        return server.catalogs(self.data, self.cfg, None, self.root / 'cache.json', self.root / 'sizes.json', self.pool)

    def tearDown(self):
        self.http.shutdown()
        self.http.server_close()
        self.thread.join()
        self.pool.shutdown()
        self.temp.cleanup()

    def fetch(self, path, **headers):
        with urlopen(Request(self.url + path, headers=headers)) as result:
            return result.status, result.read()

    def manifest(self, profile):
        return json.loads(self.fetch(f'/profiles/{profile}/manifest.json')[1])

    def extract(self, manifest, data, first=0, last=None):
        files = {}
        entries = manifest['files'][first:last]
        base = entries[0]['offset']
        for entry in entries:
            member = data[entry['offset'] - base:entry['offset'] - base + entry['stored']]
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

    def test_profiles_preserve_content_order_and_isolate_config(self):
        with urlopen(self.url + '/profiles.json') as result:
            profiles = json.load(result)['profiles']
        self.assertEqual([p['id'] for p in profiles], ['vanilla', 'modded'])
        self.assertEqual(profiles[1]['revision'], self.profiles['modded'].manifest['revision'])
        vanilla = self.profiles['vanilla'].config.decode()
        modded = self.profiles['modded'].config.decode()
        self.assertNotIn('content=Loose mod.esp', vanilla)
        self.assertIn('content=Bloodmoon.esm', vanilla)
        self.assertIn('Data/001', modded)
        self.assertLess(modded.index('content=Morrowind.esm'), modded.index('content=test.omwaddon'))
        self.assertNotIn(str(self.root), modded)
        self.assertNotIn('start=', modded)
        self.assertIn('replace=data-local', modded)

    def test_only_published_files_are_served(self):
        for path in ['/profiles/vanilla/files/../../openmw.cfg', '/profiles/vanilla/files/Data/000/.secret',
                     '/files/openmw.cfg', '/profiles/other/bundle']:
            with self.assertRaises(HTTPError) as result:
                urlopen(self.url + path)
            self.assertEqual(result.exception.code, 404)
            result.exception.close()

    def test_range_and_hash(self):
        path = '/profiles/vanilla/files/Data/000/Morrowind.esm'
        status, data = self.fetch(path, Range='bytes=2-5')
        self.assertEqual((status, data), (206, b'2345'))
        entry = next(e for e in self.manifest('vanilla')['files'] if e['path'].endswith('/Morrowind.esm'))
        self.assertEqual(entry['sha256'], server.digest(self.data / 'Morrowind.esm'))

    def test_source_change_rejected(self):
        (self.data / 'Morrowind.esm').write_bytes(b'changed')
        with self.assertRaises(HTTPError) as result:
            urlopen(self.url + '/profiles/vanilla/files/Data/000/Morrowind.esm')
        self.assertEqual(result.exception.code, 409)
        result.exception.close()

    def test_symlinks_are_not_published(self):
        (self.data / 'link').symlink_to(self.cfg)
        profiles = self.build()
        self.assertFalse(any(e['path'].endswith('/link') for e in profiles['vanilla'].manifest['files']))

    def test_revision_changes_with_configuration(self):
        revision = self.profiles['modded'].manifest['revision']
        with self.cfg.open('a') as output:
            output.write('fallback=Test,1\n')
        self.assertNotEqual(revision, self.build()['modded'].manifest['revision'])

    def test_both_profiles_are_bundled_and_deterministic(self):
        for profile in ('vanilla', 'modded'):
            manifest = self.manifest(profile)
            status, bundle = self.fetch(f'/profiles/{profile}/bundle')
            self.assertEqual(status, 200)
            self.assertEqual(manifest['bundle'], dict(format=server.BUNDLE_FORMAT, size=len(bundle)))
            self.assertEqual(self.fetch(f'/profiles/{profile}/bundle')[1], bundle)
            end = 0
            for entry in manifest['files']:
                self.assertEqual(entry['offset'], end)
                end += entry['stored']
            self.assertEqual(end, len(bundle))
            self.assertEqual(len(self.extract(manifest, bundle)), len(manifest['files']))
        encodings = {e['path']: e['encoding'] for e in self.manifest('vanilla')['files']}
        self.assertEqual(encodings['Data/000/Textures/large.dds'], 'deflate')
        self.assertEqual(encodings['Data/000/Morrowind.esm'], 'store')
        self.assertEqual(encodings['Data/000/empty.txt'], 'store')

    def test_bundle_ranges_cover_runs_of_files(self):
        manifest = self.manifest('modded')
        files = manifest['files']
        first, last = 2, len(files) - 2
        start, end = files[first]['offset'], files[last - 1]['offset'] + files[last - 1]['stored'] - 1
        status, run = self.fetch('/profiles/modded/bundle', Range=f'bytes={start}-{end}')
        self.assertEqual(status, 206)
        self.assertEqual(len(self.extract(manifest, run, first, last)), last - first)
        # A range starting inside a member matches the full stream.
        full = self.fetch('/profiles/modded/bundle')[1]
        self.assertEqual(self.fetch('/profiles/modded/bundle', Range='bytes=7-100')[1], full[7:101])

    def test_member_sizes_are_cached(self):
        self.assertGreater(self.measured, 0)
        self.measured = 0
        self.build()
        self.assertEqual(self.measured, 0)
        (self.mod / 'new.esp').write_bytes(b'new plugin ' * 100)
        self.build()
        self.assertEqual(self.measured, 1)

    def test_refresh_publishes_changes(self):
        revision = self.profiles['modded'].manifest['revision']
        self.assertEqual(self.catalog.refresh(), [])
        (self.mod / 'test.omwaddon').write_bytes(b'mod, updated')
        self.assertEqual(self.catalog.refresh(), ['modded'])
        manifest = self.manifest('modded')
        self.assertNotEqual(manifest['revision'], revision)
        self.assertEqual(len(self.extract(manifest, self.fetch('/profiles/modded/bundle')[1])), len(manifest['files']))

    def test_change_during_download_closes_connection(self):
        (self.mod / 'big.bsa').write_bytes(b'replaced')
        with self.assertRaises(Exception):
            self.fetch('/profiles/modded/bundle')


if __name__ == '__main__':
    unittest.main()
