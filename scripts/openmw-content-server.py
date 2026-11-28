#!/usr/bin/env python3
"""Discoverable, read-only LAN OpenMW content distribution service."""
import argparse
import bisect
import collections
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import threading
import time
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


CHUNK = 1024 * 1024
# Members up to this size are compressed whole on worker threads ahead of the stream, so that large archives compress
# in parallel; the queue holds at most PREFETCH_BYTES of compressed data. Larger members are compressed inline.
PREFETCH_MEMBER = 512 * 1024 * 1024
PREFETCH_BYTES = 1024 * 1024 * 1024
PREFETCH_MEMBERS = 4096
# Identifies the compressed member sizes cached on disk: they depend on the format and the deflate level.
SIZES_FORMAT = BUNDLE_FORMAT + '/zlib-6'


class ContentChanged(Exception):
    pass


def deflate_chunks(source):
    """Raw DEFLATE of a file, read in fixed blocks so that measuring and serving give the same bytes."""
    compressor = zlib.compressobj(6, zlib.DEFLATED, -15)
    for block in iter(lambda: source.read(CHUNK), b''):
        output = compressor.compress(block)
        if output:
            yield output
    yield compressor.flush()


def member_chunks(path, signature, encoding):
    with path.open('rb') as source:
        if file_signature(path, os.fstat(source.fileno())) != signature:
            raise ContentChanged(str(path))
        if encoding == 'store':
            yield from iter(lambda: source.read(CHUNK), b'')
        else:
            yield from deflate_chunks(source)


def measure_member(path):
    """The member's stored size and encoding: deflate, unless that does not make it smaller."""
    with path.open('rb') as source:
        size = os.fstat(source.fileno()).st_size
        stored = sum(len(chunk) for chunk in deflate_chunks(source))
    return [stored, 'deflate'] if stored < size else [size, 'store']


class Bundle:
    """A profile's files as one stream, generated on demand rather than stored.

    Files are concatenated in manifest order; each is one raw-deflate stream or stored as-is. The members' sizes are
    measured once (and cached by content hash), which fixes every file's offset, so a client can request any range,
    such as the files it is missing, and compression runs only for what is sent."""

    def __init__(self, members):
        self.members = members  # (offset, stored, encoding, path, signature)
        self.offsets = [member[0] for member in members]
        self.size = members[-1][0] + members[-1][1] if members else 0

    def stream(self, start, end, write, pool):
        """Writes bytes start..end (inclusive). Raises ContentChanged if a source file changed."""
        index = bisect.bisect_right(self.offsets, start) - 1
        skip = start - self.offsets[index]
        remaining = end - start + 1
        pending = collections.deque()
        queued = 0
        following = index

        def prefetch():
            nonlocal following, queued
            while (following < len(self.members) and len(pending) < PREFETCH_MEMBERS
                   and queued < PREFETCH_BYTES):
                offset, stored, encoding, path, signature = self.members[following]
                if offset > end:
                    break
                future = None
                if stored <= PREFETCH_MEMBER:
                    future = pool.submit(lambda m=self.members[following]: b''.join(member_chunks(*m[3:5], m[2])))
                    queued += stored
                pending.append((following, future))
                following += 1

        try:
            while remaining > 0:
                prefetch()
                member_index, future = pending.popleft()
                offset, stored, encoding, path, signature = self.members[member_index]
                if future:
                    queued -= stored
                    chunks = [future.result()]
                else:
                    chunks = member_chunks(path, signature, encoding)
                produced = 0
                for chunk in chunks:
                    produced += len(chunk)
                    if skip:
                        dropped = min(skip, len(chunk))
                        chunk = chunk[dropped:]
                        skip -= dropped
                    if chunk:
                        chunk = chunk[:remaining]
                        write(chunk)
                        remaining -= len(chunk)
                        if remaining == 0:
                            break
                if remaining and produced != stored:
                    raise ContentChanged(str(path))
        finally:
            for member_index, future in pending:
                if future:
                    future.cancel()


def with_bundle(catalog, sizes, pool):
    manifest, config, sources = catalog
    unmeasured = {}
    for entry in manifest['files']:
        if entry['sha256'] not in sizes:
            unmeasured.setdefault(entry['sha256'], sources[entry['path']][0])
    if unmeasured:
        print(f'Measuring {len(unmeasured)} compressed files...', flush=True)
        for sha, measured in zip(unmeasured, pool.map(measure_member, unmeasured.values())):
            sizes[sha] = measured
    files, members, offset = [], [], 0
    for entry in manifest['files']:
        stored, encoding = sizes[entry['sha256']]
        path, signature = sources[entry['path']]
        files.append(dict(entry, offset=offset, stored=stored, encoding=encoding))
        members.append((offset, stored, encoding, path, signature))
        offset += stored
    bundle = Bundle(members)
    manifest = dict(manifest, files=files, bundle=dict(format=BUNDLE_FORMAT, size=bundle.size))
    return manifest, config, sources, bundle


class Profile:
    def __init__(self, manifest, config, sources, bundle):
        self.manifest = manifest
        self.manifest_json = json.dumps(manifest).encode()
        self.config = config
        self.sources = sources
        self.bundle = bundle


def catalogs(data, config_path, local_data, cache_path, sizes_path, pool):
    cache = json.loads(cache_path.read_text()) if cache_path.exists() else {}
    vanilla_lines = [('content', name) for name in VANILLA[:3]] + [('fallback-archive', name) for name in VANILLA[3:]]
    for name in VANILLA:
        if not (data / name).is_file():
            raise ValueError(f'Missing vanilla file: {name}')
    vanilla = profile_catalog([data], vanilla_lines, cache)
    save_cache(cache, cache_path)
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
    modded = profile_catalog(roots, lines, cache)
    save_cache(cache, cache_path)

    stored = json.loads(sizes_path.read_text()) if sizes_path.exists() else {}
    sizes = stored.get('members', {}) if stored.get('format') == SIZES_FORMAT else {}
    profiles = {name: Profile(*with_bundle(catalog, sizes, pool))
                for name, catalog in (('vanilla', vanilla), ('modded', modded))}
    # Keep only the sizes of current files, so the cache does not grow with every edit.
    current = {entry['sha256'] for profile in profiles.values() for entry in profile.manifest['files']}
    save_cache(dict(format=SIZES_FORMAT, members={sha: sizes[sha] for sha in current}), sizes_path)
    return profiles


def save_cache(cache, cache_path):
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = cache_path.with_suffix('.tmp')
    temporary.write_text(json.dumps(cache))
    temporary.replace(cache_path)


class Catalog:
    """The published profiles, rebuilt when the source content or configuration changes."""

    def __init__(self, build):
        self._build = build
        self._lock = threading.Lock()
        self._set(build())

    def _set(self, profiles):
        listing = json.dumps(dict(version=1, profiles=[
            dict(id=key, name=key.title(), files=len(profile.manifest['files']),
                 size=sum(entry['size'] for entry in profile.manifest['files']),
                 revision=profile.manifest['revision'], download=profile.bundle.size)
            for key, profile in profiles.items()])).encode()
        with self._lock:
            self._profiles, self._listing = profiles, listing

    def current(self):
        with self._lock:
            return self._profiles, self._listing

    def refresh(self):
        """Rebuilds the profiles; returns the names of those whose revision changed."""
        profiles = self._build()
        previous, _ = self.current()
        changed = [name for name, profile in profiles.items()
                   if name not in previous or previous[name].manifest['revision'] != profile.manifest['revision']]
        if changed:
            self._set(profiles)
        return changed


def handler(catalog, pool):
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
            profiles, listing = catalog.current()
            route = unquote(urlsplit(self.path).path)
            if route == '/profiles.json':
                self.send_bytes(listing, 'application/json', head)
                return
            parts = route.split('/', 3)
            if len(parts) != 4 or parts[1] != 'profiles' or parts[2] not in profiles:
                self.send_error(404)
                return
            profile = profiles[parts[2]]
            route = '/' + parts[3]
            if route == '/manifest.json':
                self.send_bytes(profile.manifest_json, 'application/json', head)
            elif route == '/openmw.cfg':
                self.send_bytes(profile.config, 'text/plain', head)
            elif route == '/bundle':
                self.send_bundle(profile.bundle, head)
            elif route.startswith('/files/') and route.removeprefix('/files/') in profile.sources:
                self.send_file(*profile.sources[route.removeprefix('/files/')], head)
            else:
                self.send_error(404)

        def send_bytes(self, data, content_type, head):
            self.send_response(200)
            self.send_header('Content-Type', content_type)
            self.send_header('Content-Length', str(len(data)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            if not head:
                self.wfile.write(data)

        def byte_range(self, size):
            """(start, end, partial) for the request, or None after sending 416."""
            byte_range = self.headers.get('Range')
            if not byte_range:
                return 0, size - 1, False
            match = re.fullmatch(r'bytes=(\d+)-(\d*)', byte_range)
            start = int(match[1]) if match else size
            end = min(int(match[2]) if match and match[2] else size - 1, size - 1)
            if start > end or start >= size:
                self.send_error(416)
                return None
            return start, end, True

        def send_headers(self, start, end, size, partial):
            self.send_response(206 if partial else 200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('Content-Length', str(max(0, end - start + 1)))
            if partial:
                self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
            self.end_headers()

        def send_bundle(self, bundle, head):
            requested = self.byte_range(bundle.size)
            if requested is None:
                return
            start, end, partial = requested
            self.send_headers(start, end, bundle.size, partial)
            if head or end < start:
                return
            try:
                bundle.stream(start, end, self.wfile.write, pool)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except ContentChanged:
                # The response is under way; dropping the connection makes the client retry with the new manifest.
                print('Content changed during a bundle download; closing the connection.', flush=True)
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)

        def send_file(self, path, signature, head):
            try:
                source = path.open('rb')
            except OSError:
                self.send_error(409, 'Content changed; retry with the new manifest')
                return
            with source:
                stat = os.fstat(source.fileno())
                if file_signature(path, stat) != signature:
                    self.send_error(409, 'Content changed; retry with the new manifest')
                    return
                requested = self.byte_range(stat.st_size)
                if requested is None:
                    return
                start, end, partial = requested
                self.send_headers(start, end, stat.st_size, partial)
                if head:
                    return
                source.seek(start)
                remaining = end - start + 1
                try:
                    while remaining > 0:
                        block = source.read(min(CHUNK, remaining))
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
    parser.add_argument('--rescan', type=float, default=120,
                        help='Seconds between checks for changed content or configuration (0 disables)')
    args = parser.parse_args()
    args.state.mkdir(parents=True, exist_ok=True, mode=0o700)
    # Bundles used to be stored here; they are now generated while they are downloaded.
    shutil.rmtree(args.state / 'bundles', ignore_errors=True)
    pool = ThreadPoolExecutor(max_workers=os.cpu_count() or 4)
    print('Indexing Vanilla and Modded profiles...', flush=True)
    catalog = Catalog(lambda: catalogs(args.data, args.config, args.local_data, args.state / 'hashes.json',
                                       args.state / 'bundle-sizes.json', pool))
    for name, profile in catalog.current()[0].items():
        print(f'{name.title()}: {len(profile.manifest["files"])} files, revision {profile.manifest["revision"][:12]}',
              flush=True)
    if args.rescan > 0:
        def rescan():
            while True:
                time.sleep(args.rescan)
                try:
                    for name in catalog.refresh():
                        revision = catalog.current()[0][name].manifest['revision']
                        print(f'{name.title()} changed; now revision {revision[:12]}', flush=True)
                except Exception as error:  # Keep serving the last good catalog.
                    print(f'Rescan failed: {error}', flush=True)
        threading.Thread(target=rescan, daemon=True).start()
    server = ThreadingHTTPServer((args.bind, args.port), handler(catalog, pool))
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
