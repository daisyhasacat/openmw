import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import unittest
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
        (self.data / '.secret').write_text('private')
        self.mod = self.root / 'Mod'
        self.mod.mkdir()
        (self.mod / 'test.omwaddon').write_bytes(b'mod')
        self.cfg = self.root / 'openmw.cfg'
        self.cfg.write_text(f'data="{self.data}"\ndata="{self.mod}"\ncontent=Morrowind.esm\ncontent=test.omwaddon\nstart=Somewhere\n')
        self.profiles = server.catalogs(self.data, self.cfg, None, self.root / 'cache.json')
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

    def test_revision_changes_with_configuration(self):
        revision = self.profiles['modded'][0]['revision']
        with self.cfg.open('a') as output:
            output.write('fallback=Test,1\n')
        profiles = server.catalogs(self.data, self.cfg, None, self.root / 'cache.json')
        self.assertNotEqual(revision, profiles['modded'][0]['revision'])


if __name__ == '__main__':
    unittest.main()
