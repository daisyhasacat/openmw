# Cloud saves (SaveSpace)

With `-DOPENMW_USE_SAVESPACE=ON`, the game syncs its saved games with a [SaveSpace](../../SaveSpace) server, a
self-hosted cloud save service. A save made on one device shows up on the others within a few seconds, including in a
game that is already running.

## Building

SaveSpace is a Rust library; CMake builds it with cargo as part of the `openmw` target.

```sh
cmake -S . -B build-metal -DOPENMW_USE_SAVESPACE=ON -DSAVESPACE_ROOT=/path/to/SaveSpace
cmake --build build-metal --target openmw -j12
```

It needs `cargo` on the `PATH`. The library is built in `<build dir>/savespace` for the same deployment target as the
C++ code.

For iOS, pass the same two options to `CI/ios/build.sh`. The library is cross-compiled for `aarch64-apple-ios`, which
Homebrew's Rust cannot do: install rustup (`rustup target add aarch64-apple-ios`). CMake prefers rustup's
`~/.cargo/bin/cargo` for iOS builds.

## Using it

On macOS the game uses the login of the `savespace` command line tool, from SaveSpace's folder
(`~/Library/Application Support/SaveSpace`, or `$SAVESPACE_HOME`):

```sh
savespace login https://saves.example.com --user <name>
```

On iOS, log in on the launcher's **Cloud Saves** page (`apps/launcher/macos/Sources/CloudSavesView.swift`), which
also shows the account and has **Sync Now** and **Log Out**. The login is kept in the app container's
`Library/Application Support/SaveSpace`. A server on the local network triggers iOS's local network permission
prompt; the app's `NSLocalNetworkUsageDescription` mentions saves.

Not logged in, the game runs as usual and logs `SaveSpace: not logged in` once. The macOS launcher has no login page
yet.

## What the game does

All in `apps/openmw/mwstate/statemanagerimp.cpp`, behind `OPENMW_USE_SAVESPACE`:

- **Startup**: the `StateManager` constructor syncs the `saves` folder once, blocking, so the menus list the latest
  saves from other devices, then starts SaveSpace's background sync. The game id on the server is `openmw` and the
  synced files are `<character>/<slot>.omwsave`.
- **Saving and deleting**: `finishPendingSave()` (once the file is written) and `deleteGame()` call
  `savespace_notify()`. The upload happens on SaveSpace's thread a couple of seconds later.
- **Saves from other devices**: SaveSpace's thread downloads them and sets a flag; `StateManager::update()` then
  rescans the saves (`CharacterManager::rescan()`), unless a save is pending, a load is requested, the "load last
  save" question is open, or the save/load dialog is open. The dialog holds pointers to characters and slots, so it
  reports itself through `setSaveListInUse()`, and the rescan waits until it closes; its next `onOpen()` lists the new
  saves. `rescan()` reloads characters in place, so the current character keeps its address.
- **Conflicts**: when a save changed on two devices before either synced, SaveSpace keeps both. The other version is
  saved as `<slot> (conflict from <device> <time>).omwsave` and appears as a normal save; the player gets a message.
- **Quitting**: the destructor frees the SaveSpace client, which finishes a requested sync first, so a save made
  right before quitting is uploaded.
- **Logs**: `SaveSpace:` lines in `openmw.log` for the startup sync, each background sync that changed something,
  and errors.

## Testing

Run an isolated instance (`docs/agent-testing.md`) with `SAVESPACE_HOME` pointing at a test login, so your own
SaveSpace configuration is not used. `menu.saveGame` only works inside engine handlers, so to save from the console use
a small menu script that saves in `onFrame` when a storage value is set.
