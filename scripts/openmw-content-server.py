#!/usr/bin/env python3
"""Discoverable, read-only LAN OpenMW content distribution service."""
import argparse
import hashlib
import json
import os
import signal
from pathlib import Path
import subprocess
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlsplit

VANILLA = ('Morrowind.esm', 'Tribunal.esm', 'Bloodmoon.esm',
           'Morrowind.bsa', 'Tribunal.bsa', 'Bloodmoon.bsa')
# Files are concatenated in manifest order; each is one raw-deflate stream or stored as-is.
BUNDLE_FORMAT = 'deflate-members-v1'

def digest(path):
    sha = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            sha.update(block)
    return sha.hexdigest()


def read_config(path):
    values = []
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith('#') or '=' not in line:
            continue
        key, value = line.split('=', 1)
        values.append((key.strip(), value.strip()))
    if any(key == 'config' for key, value in values):
        raise ValueError('Export a single resolved openmw.cfg without extra config= includes')
    return values


def profile_catalog(roots, lines, cache):
    entries, sources = [], {}
    for index, root in enumerate(roots):
        root = root.expanduser().resolve(strict=True)
        for directory, dirs, files in os.walk(root, followlinks=False):
            dirs[:] = sorted(d for d in dirs if not d.startswith('.') and not (Path(directory) / d).is_symlink())
            for name in sorted(files):
                path = Path(directory) / name
                if name.startswith('.') or path.is_symlink() or not path.is_file():
                    continue
                relative = f'Data/{index:03}/' + path.relative_to(root).as_posix()
                stat = path.stat()
                signature = file_signature(path, stat)
                previous = cache.get(str(path), {})
                sha = previous.get('sha256') if previous.get('signature') == signature else digest(path)
                cache[str(path)] = dict(signature=signature, sha256=sha)
                entries.append(dict(path=relative, size=stat.st_size, sha256=sha))
                sources[relative] = (path, signature)
    config = ('# LAN content profile. Engine resources are inherited from the app.\n'
              'replace=content\nreplace=data-local\nreplace=fallback-archive\nreplace=groundcover\n'
              'data-local="?userdata?data"\n'
              + ''.join(f'data="{{{{CONTENT_ROOT}}}}/Data/{index:03}"\n' for index in range(len(roots)))
              + ''.join(f'{key}={value}\n' for key, value in lines)).encode()
    revision = hashlib.sha256(json.dumps(entries, sort_keys=True).encode() + config).hexdigest()
    manifest = dict(version=1, revision=revision, files=entries,
                    config=dict(size=len(config), sha256=hashlib.sha256(config).hexdigest()))
    return manifest, config, sources


def file_signature(path, stat):
    return [str(path), stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns]


def build_bundle(name, manifest, sources, directory):
    """Packs a profile into one file so clients need a single (resumable) request.

    The bundle is cached by revision. Its members are recorded in the manifest
    entries (offset, stored size, encoding) so a client can resume at any file."""
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f'{name}-{manifest["revision"]}.bundle'
    index_path = path.with_suffix('.json')
    try:
        index = json.loads(index_path.read_text())
        if (index.get('format') == BUNDLE_FORMAT and len(index.get('members', ())) == len(manifest['files'])
                and path.stat().st_size == index.get('size')):
            return path, index
    except (OSError, ValueError):
        pass
    for stale in directory.glob(f'{name}-*'):
        stale.unlink()
    print(f'Packaging the {name.title()} bundle...', flush=True)
    temporary = path.with_suffix('.tmp')
    members = []
    with temporary.open('wb') as output:
        for entry in manifest['files']:
            source, signature = sources[entry['path']]
            offset = output.tell()
            with source.open('rb') as data:
                if file_signature(source, os.fstat(data.fileno())) != signature:
                    raise ValueError(f'Content changed while packaging: {entry["path"]}')
                sha = hashlib.sha256()
                compressor = zlib.compressobj(6, zlib.DEFLATED, -15)
                for block in iter(lambda: data.read(1024 * 1024), b''):
                    sha.update(block)
                    output.write(compressor.compress(block))
                output.write(compressor.flush())
                if sha.hexdigest() != entry['sha256']:
                    raise ValueError(f'Content changed while packaging: {entry["path"]}')
                encoding, stored = 'deflate', output.tell() - offset
                if stored >= entry['size']:
                    # Already-compressed data: store it unchanged.
                    output.seek(offset)
                    output.truncate()
                    data.seek(0)
                    for block in iter(lambda: data.read(1024 * 1024), b''):
                        output.write(block)
                    encoding, stored = 'store', entry['size']
            members.append(dict(offset=offset, stored=stored, encoding=encoding))
        output.flush()
        os.fsync(output.fileno())
    index = dict(format=BUNDLE_FORMAT, size=temporary.stat().st_size, members=members)
    temporary.replace(path)
    temporary = index_path.with_suffix('.tmp')
    temporary.write_text(json.dumps(index))
    temporary.replace(index_path)
    return path, index


def with_bundle(name, catalog, directory):
    manifest, config, sources = catalog
    path, index = build_bundle(name, manifest, sources, directory)
    manifest = dict(manifest, files=[dict(entry, **member) for entry, member in zip(manifest['files'], index['members'])],
                    bundle=dict(format=BUNDLE_FORMAT, size=index['size']))
    return manifest, config, sources, (path, file_signature(path, path.stat()))


def catalogs(data, config_path, local_data, cache_path, bundle_directory=None):
    cache = json.loads(cache_path.read_text()) if cache_path.exists() else {}
    vanilla_lines = [('content', name) for name in VANILLA[:3]] + [('fallback-archive', name) for name in VANILLA[3:]]
    for name in VANILLA:
        if not (data / name).is_file():
            raise ValueError(f'Missing vanilla file: {name}')
    vanilla = profile_catalog([data], vanilla_lines, cache)
    # Persist hashes before the (slow, first-run) packaging step.
    save_cache(cache, cache_path)
    if bundle_directory:
        vanilla = with_bundle('vanilla', vanilla, bundle_directory)
    else:
        vanilla = (*vanilla, None)
    values = read_config(config_path)
    roots = []
    for key, value in values:
        if key in ('data', 'data-local'):
            path = Path(value.strip('"')).expanduser()
            if not path.is_absolute():
                path = config_path.parent / path
            if path not in roots:
                roots.append(path)
    if local_data and local_data.is_dir() and local_data not in roots:
        roots.append(local_data)
    lines = [(key, value) for key, value in values
             if key in ('content', 'groundcover', 'fallback-archive', 'fallback', 'encoding')]
    modded = (*profile_catalog(roots, lines, cache), None)
    save_cache(cache, cache_path)
    return {'vanilla': vanilla, 'modded': modded}


def save_cache(cache, cache_path):
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = cache_path.with_suffix('.tmp')
    temporary.write_text(json.dumps(cache))
    temporary.replace(cache_path)


def handler(profiles):
    profile_list = json.dumps(dict(version=1, profiles=[
        dict(id=key, name=key.title(), files=len(value[0]['files']),
             size=sum(entry['size'] for entry in value[0]['files']),
             **(dict(download=value[0]['bundle']['size']) if value[3] else {}))
        for key, value in profiles.items()])).encode()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, format, *args):
            # Never put request paths or authorization material in logs.
            print(f'{self.client_address[0]} {self.command} {getattr(self, "response_status", "-")}', flush=True)

        def send_response(self, code, message=None):
            self.response_status = code
            super().send_response(code, message)

        def do_HEAD(self):
            self.serve(head=True)

        def do_GET(self):
            self.serve(head=False)

        def serve(self, head):
            route = unquote(urlsplit(self.path).path)
            if route == '/profiles.json':
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(profile_list)))
                self.end_headers()
                if not head:
                    self.wfile.write(profile_list)
                return
            parts = route.split('/', 3)
            if len(parts) != 4 or parts[1] != 'profiles' or parts[2] not in profiles:
                self.send_error(404)
                return
            manifest, config, sources, bundle = profiles[parts[2]]
            route = '/' + parts[3]
            if route in ('/manifest.json', '/openmw.cfg'):
                data = json.dumps(manifest).encode() if route == '/manifest.json' else config
                self.send_response(200)
                self.send_header('Content-Type', 'application/json' if route == '/manifest.json' else 'text/plain')
                self.send_header('Content-Length', str(len(data)))
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                if not head:
                    self.wfile.write(data)
                return
            if route == '/bundle' and bundle:
                self.send_file(*bundle, head)
                return
            relative = route.removeprefix('/files/') if route.startswith('/files/') else ''
            if relative not in sources:
                self.send_error(404)
                return
            self.send_file(*sources[relative], head)

        def send_file(self, path, signature, head):
            try:
                source = path.open('rb')
            except OSError:
                self.send_error(409, 'Content changed; restart server')
                return
            with source:
                stat = os.fstat(source.fileno())
                if file_signature(path, stat) != signature:
                    self.send_error(409, 'Content changed; restart server')
                    return
                start, end = 0, stat.st_size - 1
                byte_range = self.headers.get('Range')
                if byte_range:
                    import re
                    match = re.fullmatch(r'bytes=(\d+)-(\d*)', byte_range)
                    if not match:
                        self.send_error(416)
                        return
                    start = int(match[1])
                    end = min(int(match[2]) if match[2] else end, end)
                    if start > end or start >= stat.st_size:
                        self.send_error(416)
                        return
                self.send_response(206 if byte_range else 200)
                self.send_header('Content-Type', 'application/octet-stream')
                self.send_header('Accept-Ranges', 'bytes')
                self.send_header('Content-Length', str(max(0, end - start + 1)))
                if byte_range:
                    self.send_header('Content-Range', f'bytes {start}-{end}/{stat.st_size}')
                self.end_headers()
                if not head:
                    source.seek(start)
                    remaining = end - start + 1
                    try:
                        while remaining > 0:
                            block = source.read(min(1024 * 1024, remaining))
                            if not block:
                                break
                            self.wfile.write(block)
                            remaining -= len(block)
                    except (BrokenPipeError, ConnectionResetError):
                        pass
    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data', type=Path, required=True)
    parser.add_argument('--state', type=Path, required=True, help='Persistent manifest hash cache')
    parser.add_argument('--config', type=Path, required=True, help='Desktop modded openmw.cfg')
    parser.add_argument('--local-data', type=Path, help='Desktop data-local directory, if inherited')
    parser.add_argument('--bind', default='0.0.0.0')
    parser.add_argument('--port', type=int, default=8765)
    parser.add_argument('--name', default='OpenMW Content')
    parser.add_argument('--no-bonjour', action='store_true')
    args = parser.parse_args()
    args.state.mkdir(parents=True, exist_ok=True, mode=0o700)
    print('Indexing Vanilla and Modded profiles...', flush=True)
    profiles = catalogs(args.data, args.config, args.local_data, args.state / 'hashes.json', args.state / 'bundles')
    server = ThreadingHTTPServer((args.bind, args.port), handler(profiles))
    server.daemon_threads = True
    advertisement = None
    if not args.no_bonjour:
        advertisement = subprocess.Popen(['/usr/bin/dns-sd', '-R', args.name, '_openmw-content._tcp',
                                          'local.', str(server.server_port), 'version=1', 'path=/profiles.json'],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(f'LAN content service ready on port {server.server_port}; no authentication.', flush=True)
    def stop(signum, frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if advertisement:
            advertisement.terminate()
            advertisement.wait()


if __name__ == '__main__':
    main()
