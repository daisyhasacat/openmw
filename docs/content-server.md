# LAN content server and iOS downloader

The service publishes two read-only profiles over HTTP and advertises
`_openmw-content._tcp.local.` using Bonjour. There is no authentication: every
computer or phone that can reach the service port can download the published files.
Use it on your local network; it is not an internet hosting service.

- **Vanilla**: all non-hidden, non-symlink files in the main Morrowind Data Files
  directory; enables only Morrowind.esm, Tribunal.esm and Bloodmoon.esm, plus their
  BSA archives. Loose overrides already in that folder remain present.
- **Modded**: all non-hidden, non-symlink files in the configured `data` directories
  and optional inherited `data-local` directory. The profile preserves directory
  precedence, content/groundcover order, archive order, fallbacks and encoding.
  Desktop paths are replaced with downloaded sandbox paths. Saves, screenshots,
  desktop settings.cfg and desktop-only launch options are not exported.

Both profiles are offered as one compressed bundle, so the app makes one request for a
first download instead of one per file, and a few range requests for an update.

The config input must be a single openmw.cfg without additional `config=` includes.
Mod folders containing source code or other non-hidden files also publish those
files. Only select directories you intend to share. Symbolic links are excluded.

## Run once

```sh
python3 scripts/openmw-content-server.py \
  --data '/path/to/Morrowind/Data Files' \
  --config '/path/to/desktop/openmw.cfg' \
  --local-data '/path/to/inherited/openmw/data' \
  --state '/path/to/persistent/server-state'
```

The default listener is `0.0.0.0:8765`. HTTP/1.1 connections are reused across
small-file downloads. Set `--bind 127.0.0.1 --no-bonjour` for
loopback-only tests. `--name` selects the display name. On the first start the server
hashes every file and measures its compressed size, using all CPU cores; this takes a
few minutes for large mod setups, and discovery starts after both profiles are ready.
Both are cached in the state directory (`hashes.json`, `bundle-sizes.json`), so later
starts only process new or changed files. Bundles are compressed while they are
downloaded rather than stored, so they need no extra disk space.

Every `--rescan` seconds (default 120; 0 disables) the server checks the content and
configuration for changes and publishes new revisions, so editing your mods or load
order needs no restart; the app then offers an update. A source file that changes
during a download makes the server end that response (HTTP 409 for single files), and
the app retries against the new manifest rather than installing stale content.

## Install as a macOS user service

```sh
python3 scripts/openmw-content-service.py \
  --data '/path/to/Morrowind/Data Files' \
  --config '/path/to/desktop/openmw.cfg' \
  --local-data '/path/to/inherited/openmw/data'
```

This writes `~/Library/LaunchAgents/org.openmw.content-server.plist`, starts it now,
and starts it again on login. Keep the repository and Python interpreter at their
configured locations. Logs and the hash and size caches are under
`~/Library/Application Support/OpenMW Content Server/`. The server never changes
source content or your desktop OpenMW configuration.

```sh
# Restart (changes are also picked up automatically):
launchctl kickstart -k gui/$(id -u)/org.openmw.content-server
# Stop and prevent future login starts:
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/org.openmw.content-server.plist
# Remove the plist as well to uninstall.
```

## In the iOS app

Open the launcher's **Downloads** page, allow Local Network access, choose a discovered server and choose Vanilla or Modded.
The screen shows the total and compressed download sizes, and whether the selected
profile is installed and up to date or has an update. Files are written to
`Documents/Content/<revision>/Data/<directory-index>/…`, each checked against SHA-256
before it is moved into place.

The first download streams the whole bundle and unpacks each file as it arrives, so the
archive itself needs no extra storage. **Update profile** (and any retry) syncs instead:
files already in the new revision are kept, unchanged files are cloned from the installed
revision (APFS clones are instant and share storage), and only the remaining files are
downloaded, each contiguous run of them with one range request. The installed revision's
manifest is saved with it (`.omw-manifest.json`), so the app knows its files without
hashing them; switching from Vanilla to Modded reuses the Vanilla files too.

**Cancel download** stops transfers and retains verified completed files. The
previous installed profile remains playable. The server also supports HTTP byte
ranges for other clients.

The app activates `Documents/config/openmw/openmw.cfg` atomically only after all
files and the downloaded config have been verified. Its `data=` lines point to the download
through `?userconfig?../../Content/<revision>`, so installed profiles keep working when
iOS moves the app's data container after an app update or reinstall. An interrupted download keeps
the previous profile usable. The installed profile plays offline. Old profile
revisions remain on disk so switching is reversible. **Remove installed download**
removes the active downloaded files and configuration after confirmation, while
keeping saves and other revisions. You can also remove unused revisions in Files
when you need their storage back. The downloader is the launcher's **Downloads**
page, so you can switch profiles before every game without changing saves; the
launcher reloads the configuration after each install or removal.
Downloading a modded profile also downloads its scripts; desktop-specific mods may
need adaptation for iOS.

## Protocol and validation

`GET /profiles.json` lists IDs, names, file counts, sizes, compressed download sizes
and revisions. Each profile has
`/profiles/<id>/manifest.json`, `/profiles/<id>/openmw.cfg` and
`/profiles/<id>/files/<path>`. Manifest version 1 includes a SHA-256 revision,
per-file relative paths, byte sizes and hashes, plus the config size/hash.
The config uses `{{CONTENT_ROOT}}`, replaced by the app only after verification.

Each profile's manifest has `bundle: {format: "deflate-members-v1", size}` and the
profile serves `/profiles/<id>/bundle`. The bundle is the profile's files concatenated in manifest
order. Each file entry gains `offset` and `stored` (its byte range in the bundle) and
`encoding`: `deflate` (one raw DEFLATE stream, RFC 1951, without zlib or gzip
headers) or `store` (unchanged bytes, used when compression does not help). Clients
request any run of files with `Range: bytes=<first offset>-<last offset + stored - 1>`
and verify each file's size and SHA-256 after decoding. The revision covers file
contents and config, not the bundle encoding. The server compresses deterministically
(zlib level 6, fixed input blocks), so the stream always matches the measured sizes.
The manifest, config and bundle of a revision are published from the same snapshot. There is no
upload, directory-listing or arbitrary-file endpoint.

Run the HTTP tests with `python3 scripts/test_openmw_content_server.py`.
