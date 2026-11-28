# LAN content server and iOS downloader

The service publishes two read-only profiles over HTTP and advertises
`_openmw-content._tcp.local.` using Bonjour. There is no authentication: every
computer or phone that can reach the service port can download the published files.
Use it on your local network; it is not an internet hosting service.

- **Vanilla**: all non-hidden, non-symlink files in the main Morrowind Data Files
  directory; enables only Morrowind.esm, Tribunal.esm and Bloodmoon.esm, plus their
  BSA archives. Loose overrides already in that folder remain present. The server
  pre-packages this profile into one compressed bundle, which the app downloads as a
  single stream instead of one request per file.
- **Modded**: all non-hidden, non-symlink files in the configured `data` directories
  and optional inherited `data-local` directory. The profile preserves directory
  precedence, content/groundcover order, archive order, fallbacks and encoding.
  Desktop paths are replaced with downloaded sandbox paths. Saves, screenshots,
  desktop settings.cfg and desktop-only launch options are not exported.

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
loopback-only tests. `--name` selects the display name. The initial content hash
index and the Vanilla bundle may take a few minutes to build; discovery starts after
both profiles are ready. Hashes are cached between restarts, and the bundle is kept
in `<state>/bundles` and rebuilt only when the Vanilla content changes (the old
bundle is then removed). The bundle needs free space for a compressed copy of the
Vanilla files, roughly half their size for typical Morrowind data. Restart the service after changing files or configuration;
changed source files return HTTP 409 rather than stale verified content.

## Install as a macOS user service

```sh
python3 scripts/openmw-content-service.py \
  --data '/path/to/Morrowind/Data Files' \
  --config '/path/to/desktop/openmw.cfg' \
  --local-data '/path/to/inherited/openmw/data'
```

This writes `~/Library/LaunchAgents/org.openmw.content-server.plist`, starts it now,
and starts it again on login. Keep the repository and Python interpreter at their
configured locations. Logs, hash cache and the Vanilla bundle are under
`~/Library/Application Support/OpenMW Content Server/`. The server never changes
source content or your desktop OpenMW configuration.

```sh
# Restart after content changes:
launchctl kickstart -k gui/$(id -u)/org.openmw.content-server
# Stop and prevent future login starts:
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/org.openmw.content-server.plist
# Remove the plist as well to uninstall.
```

## In the iOS app

Open the launcher's **Downloads** page, allow Local Network access, choose a discovered server and choose Vanilla or Modded.
The screen displays the advertised total size, and the compressed download size for
bundled profiles, before download. Files are written to
`Documents/Content/<revision>/Data/<directory-index>/…`; each is checked against
SHA-256 and reused when retrying the same profile revision.

For a bundled profile (Vanilla), the app streams the bundle and unpacks each file as
it arrives, so no extra storage is needed for the archive itself. A retry first
re-verifies the files already present in order, then resumes the bundle at the first
missing file. Profiles without a bundle (Modded) download one file at a time; large
single-file transfers restart if interrupted.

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

`GET /profiles.json` lists IDs, names, file counts and sizes. Each profile has
`/profiles/<id>/manifest.json`, `/profiles/<id>/openmw.cfg` and
`/profiles/<id>/files/<path>`. Manifest version 1 includes a SHA-256 revision,
per-file relative paths, byte sizes and hashes, plus the config size/hash.
The config uses `{{CONTENT_ROOT}}`, replaced by the app only after verification.

A bundled profile adds `bundle: {format: "deflate-members-v1", size}` to its
manifest, a `download` size to its `/profiles.json` entry, and serves
`/profiles/<id>/bundle`. The bundle is the profile's files concatenated in manifest
order. Each file entry gains `offset` and `stored` (its byte range in the bundle) and
`encoding`: `deflate` (one raw DEFLATE stream, RFC 1951, without zlib or gzip
headers) or `store` (unchanged bytes, used when compression does not help). Clients
resume with `Range: bytes=<offset>-` at any file and verify each file's size and
SHA-256 after decoding. The revision covers file contents and config, not the
bundle encoding.
The manifest and config are published from the same startup snapshot. There is no
upload, directory-listing or arbitrary-file endpoint.

Run the HTTP tests with `python3 scripts/test_openmw_content_server.py`.
