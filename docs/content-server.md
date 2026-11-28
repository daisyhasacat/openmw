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
index may take a while; discovery starts after both profiles are ready. Hashes are
cached between restarts. Restart the service after changing files or configuration;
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
configured locations. Logs and hash cache are under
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

Allow Local Network access, choose a discovered server and choose Vanilla or Modded.
The screen displays the advertised total size before download. Files download one
at a time to `Documents/Content/<revision>/Data/<directory-index>/…`; completed files
are checked against SHA-256 and reused when retrying the same profile revision.
**Cancel download** stops transfers and retains verified completed files. The
previous installed profile remains playable. Large single-file transfers restart
if interrupted. The server also supports HTTP
byte ranges for other clients.

The app activates `Documents/config/openmw/openmw.cfg` atomically only after all
files and the downloaded config have been verified. An interrupted download keeps
the previous profile usable. **Play installed profile** works offline. Old profile
revisions remain on disk so switching is reversible. **Remove installed download**
removes the active downloaded files and configuration after confirmation, while
keeping saves and other revisions. You can also remove unused revisions in Files
when you need their storage back. The downloader runs before the engine and
always appears on app launch so you can switch profiles without changing saves.
Downloading a modded profile also downloads its scripts; desktop-specific mods may
need adaptation for iOS.

## Protocol and validation

`GET /profiles.json` lists IDs, names, file counts and sizes. Each profile has
`/profiles/<id>/manifest.json`, `/profiles/<id>/openmw.cfg` and
`/profiles/<id>/files/<path>`. Manifest version 1 includes a SHA-256 revision,
per-file relative paths, byte sizes and hashes, plus the config size/hash.
The config uses `{{CONTENT_ROOT}}`, replaced by the app only after verification.
The manifest and config are published from the same startup snapshot. There is no
upload, directory-listing or arbitrary-file endpoint.

Run the HTTP tests with `python3 scripts/test_openmw_content_server.py`.
