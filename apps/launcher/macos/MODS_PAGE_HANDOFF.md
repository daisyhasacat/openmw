# Handoff: Mods manager page for the macOS "metal" launcher

**Open VS Code to:** `~/Developer/openmw/apps/launcher/macos/`

## Goal

Add a **Mods** page to the SwiftUI launcher that:

- lists installed mods,
- links each to its Nexus / Modding-OpenMW / source (GitLab/GitHub) page,
- checks for updates via the Nexus API and updates them,
- installs new mods by Nexus id/URL,

alongside the existing **Data Files** (content list + data directories + load order) page.

## Key architecture facts (already confirmed)

- macOS uses a **SwiftUI launcher**, NOT the Qt one. `apps/launcher/CMakeLists.txt` does
  `if(APPLE) add_subdirectory(macos) return() endif()`.
- Sources live in `apps/launcher/macos/Sources/` (~17 Swift files), built with `swiftc` via
  `apps/launcher/macos/CMakeLists.txt` (`LAUNCHER_SWIFT_SOURCES` list), linking `openmw-launcher-core`.
- Pages are modeled by the `Launcher.Page` enum in `Sources/Launcher.swift`; `Launcher` is an
  `ObservableObject` with `@Published page` and lazy models (`dataFiles`, `display`, `importer`,
  `settings`, `gameSettings`, `launcherSettings`). `MainView.swift` switches on `launcher.page`
  inside a `NavigationSplitView`.
- The user's **active config is `~/Library/Preferences/openmw/openmw.cfg`** (they launch with
  `skip-menu=1`), not the launcher profile. Mods live under `/Users/hailey/Games/OpenMW Mods/`
  (Nexus folder names encode `-<modid>-<version>-<timestamp>`); the user's WIP mods are under
  `/Users/hailey/Developer/OpenMW-Mods/`. OpenMW also implicitly adds
  `~/Library/Application Support/openmw/data` as a data path.

## Status

### Done
- Wrote `Sources/ModsModel.swift` (a `@MainActor ObservableObject`). **Not yet verified to compile.**
  It implements:
  - **Discovery**: scans `gameSettings.dataDirectories`, groups dirs into mods, parses Nexus
    `name-id-version[-timestamp]` folders, strips FOMOD subfolders (`00 Core`, numbered `NN ` dirs),
    and reads git `origin` remotes (normalized to https) for WIP/dev mods.
  - **Links**: `nexusURL`, `momwURL` (Modding-OpenMW search by name), `gitRemote`.
  - **Nexus API** (URLSession, `apikey` header): `validateKey`, `checkUpdates` (compares dotted
    versions), `update(mod)`, `installNew(from:)`.
  - **Download/extract**: `URLSession.download`, percent-encodes CDN paths with spaces, extracts via
    `7z`/`7za` found in `/opt/homebrew/bin` or `/usr/local/bin` (`Process`). Backs up replaced dirs
    as `*.bak-<timestamp>`.
  - **API key persistence**: plain file `nexus-apikey` in `launcher.userConfigPath`.

### Not done (next steps, in order)
1. **Verify assumptions ModsModel.swift makes about other types** — these need checking against the
   real source, they were written from memory and are the most likely compile breakers:
   - `Launcher.userConfigPath` — does this property exist / is it named this? (check `Launcher.swift`)
   - `GameSettings.dataDirectories` returns `[SettingValue]`; `SettingValue(_:context:)` init;
     `GameSettings.isUserSetting(_:)`, `GameSettings.userContext`, `GameSettings.dataKey`,
     `GameSettings.setMultiValue(_:_:)`, `GameSettings.resourcesVfs` — confirm exact names/signatures
     in `Sources/GameSettings.swift`. Several of these (`userContext`, `dataKey`, `resourcesVfs`,
     `setMultiValue`) are **guesses** and likely wrong.
   - `ContentModel.containsDataFiles(_:String) -> Bool` — confirm in `Sources/ContentModel.swift`.
   - A `directoryExists(_:)` helper is referenced in `contentDirectories` but **not defined** — either
     add it or inline a `FileManager` check.
2. **Wire the page in:**
   - `Sources/Launcher.swift`: add `case mods` to `Page` (macOS-only), with `symbol` (e.g.
     `"shippingbox"`) and help text; add a lazy `mods` model (`lazy var mods = ModsModel(launcher: self)`);
     call `mods.loadSettings()` in `setup()`.
   - `Sources/MainView.swift`: add `case .mods: ModsView(model: launcher.mods)` to the switch.
3. **Write `Sources/ModsView.swift`** — the UI: mod list (name, installed/latest version, link
   buttons, per-row Update button + status), a "Check for Updates" button, an API-key field with
   Validate, and an "Install new mod" field (Nexus id/URL) + install-location picker. Model surface
   to bind to: `mods: [Mod]`, `apiKey`, `isChecking`, `keyStatus`, `status`, `installLocation`, and
   methods `checkUpdates()`, `update(_:)`, `installNew(from:)`, `validateKey()`, `saveApiKey()`,
   `open(_:URL?)`.
4. **Register sources** in `apps/launcher/macos/CMakeLists.txt`: add `Sources/ModsModel.swift` and
   `Sources/ModsView.swift` to `LAUNCHER_SWIFT_SOURCES`.
5. **Build:** `cmake --build ~/Developer/openmw/build-metal --target openmw-launcher`
   (fix compile errors — expect several from the guessed GameSettings API in step 1).

## Scope decisions baked into ModsModel.swift (revisit if you disagree)
- Update **replaces files in place** in each existing data dir (keeps paths, so load order/config
  untouched) and backs up the old dir as `*.bak-<ts>`.
- Install drops a new Nexus-style folder under `installLocation` (defaults to the parent of the first
  user data dir), registers only content-bearing subdirs as new `data=` entries, and leaves enabling
  plugins to the user on the Data Files page (no automatic `content=` / FOMOD option resolution —
  that's the big unimplemented piece).
- MOMW links are a name search (no stable per-mod MOMW id to derive).

## Nexus API key
The user supplied one earlier this session **in plaintext** — it's now in chat history, so it should
be **rotated on Nexus**. Don't hardcode it anywhere; the page reads it from the `nexus-apikey` file /
the API-key field.

## Related reference
See `~/.claude/projects/-Users-hailey-Developer-OpenMW-Mods/memory/openmw-install-layout.md` for the
config-path / implicit-data-dir / stale-TR-atlas details.
