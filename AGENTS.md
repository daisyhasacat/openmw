# Repository instructions

## Project overview

This is a fork of OpenMW (`origin` is upstream, `gitlab.com/OpenMW/openmw`; its main branch is `master`). The work branch is `testqt`. On macOS the game renders only with Metal; OpenMW-CS and other platforms still use OpenGL through OpenSceneGraph (OSG).

Fork-specific code:

- `components/metal/`: the Metal renderer. OSG still provides the scene graph and cull traversal; `SceneRenderer` turns the culled render leaves into Metal draws. `GuiRenderer` draws MyGUI. `lightclusters.*` bins point lights for clustered lighting.
- `files/shaders/metal/`: hand-written MSL (`world.metal`, `gui.metal`), compiled at build time into `resources/shaders/metal/openmw.metallib`. `shaderinterface.h` is shared by the shaders and C++ (uniform layout, function constants, buffer indices); keep both sides in sync, and keep its `static_assert`s passing.
- `OPENMW_RENDERER_METAL` guards Metal-only code in shared components (for example `components/sceneutil/lightmanager.cpp`, `components/sdlutil/drawablesize.cpp`, `apps/openmw/engine.cpp`). The OpenGL branches must keep working for non-Apple builds.
- World portals: `apps/openmw/mwrender/portal.*`, `components/sceneutil/portal*.hpp`, `apps/openmw/mwworld/worldimp.cpp` (portal contexts), `files/lua_examples/world_portals`. See `docs/seamless-portals.md`.
- The external console: `apps/openmw/mwgui/console.cpp`, `scripts/openmw-console.py`, `docs/openmw-external-console.md`.
- Agent testing: `scripts/openmw_agent` (isolated instances, the MCP server registered in `.mcp.json` and `.codex/config.toml`, and `scripts/openmw-agent.py`). See `docs/agent-testing.md`.
- Cloud saves: SaveSpace, built in with `-DOPENMW_USE_SAVESPACE=ON` (`apps/openmw/CMakeLists.txt`); the hooks are in `apps/openmw/mwstate/statemanagerimp.cpp`, `CharacterManager::rescan()` and `SaveGameDialog` (`setSaveListInUse`); on iOS the launcher's Cloud Saves page (`apps/launcher/macos/Sources/CloudSavesView.swift`) logs in. See `docs/savespace.md`.
- The game bridge: `apps/openmw/bridge.*`, a Unix socket (`OPENMW_BRIDGE_SOCKET`) through which another program, the A Hat in Time port, reads collision around the player, moves the player and shows its own frames of the character in the player's place (`Metal::Renderer::setOverlay`). See `docs/game-bridge.md`.
- Golden-image tests: `scripts/golden` captures fixed views and compares them with references; run them before and after renderer changes. See `docs/golden-images.md`.
- macOS packages: `.github/workflows/metal-macos.yml` builds, tests and publishes the `.dmg` in the GitHub mirror (`github` remote); the GitLab fork has no macOS runners. See `docs/macos-ci.md`.
- Benchmarks: `scripts/benchmark` (a Lua mod and `openmw-benchmark.py`), which run on this build and on vanilla upstream. See `docs/benchmarks.md`.

## Building

- Dependencies are OpenMW's prebuilt vcpkg package in `/Users/hailey/Developer/openmw-deps` (tag `2026-10-10`, see `CI/macos/deps_versions.sh`). Never point a build at dependencies in a temporary or scratchpad directory; they get deleted and break the build. Qt 6.11.2, needed for the launcher, wizard and OpenMW-CS, is in `/Users/hailey/Developer/Qt/6.11.2/macos`.
- The Metal shader compiler is a separate Xcode component. If `xcrun -sdk macosx metal --version` fails, install it with `xcodebuild -downloadComponent MetalToolchain`.
- The working build directory is `build-metal` (RelWithDebInfo, Ninja). `build/` is an old OpenGL build that no longer configures on macOS; do not use it.
- Incremental build: `cmake --build build-metal --target openmw components-tests -j12`
- Tests: `build-metal/OpenMW.app/Contents/MacOS/components-tests`. Seven `FromQuat/MiscToEulerAnglesZYXQuatTest` cases fail on this machine independently of this fork's changes; report any other failure.
- `build-metal` is configured with Qt and `BUILD_LAUNCHER=ON`. The game is `build-metal/OpenMW.app/Contents/MacOS/openmw` and the launcher, which starts that game, is `openmw-launcher` next to it. The launcher in `build/` starts the old OpenGL game; do not use it.
- Fresh configure, if `build-metal` must be recreated:

  ```sh
  cmake -S . -B build-metal -G Ninja \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_TOOLCHAIN_FILE=/Users/hailey/Developer/openmw-deps/scripts/buildsystems/vcpkg.cmake \
    -DVCPKG_TARGET_TRIPLET=arm64-osx-dynamic \
    -DVCPKG_INSTALLED_DIR=/Users/hailey/Developer/openmw-deps/installed \
    -DVCPKG_MANIFEST_MODE=OFF \
    -DCMAKE_PREFIX_PATH=/Users/hailey/Developer/openmw-deps/installed/arm64-osx-dynamic \
    -DOPENMW_USE_SYSTEM_YAML_CPP=OFF \
    -DBUILD_COMPONENTS_TESTS=ON
  ```

  For the launcher, wizard and OpenMW-CS, add Qt to `CMAKE_PREFIX_PATH` (separated by `;`) and pass `-DBUILD_LAUNCHER=ON -DBUILD_WIZARD=ON -DBUILD_OPENCS=ON`.

## Updating from upstream

Merge upstream into the work branch; do not rebase, since the branch already contains merges and rebasing rewrites published history.

1. Start from a clean working tree on `testqt`. Commit or ask about any uncommitted work first.
2. `git fetch origin master`, then review what is coming: `git log --oneline HEAD..origin/master`, and the files changed on both sides since the merge base: `comm -12 <(git diff --name-only $(git merge-base HEAD origin/master) HEAD | sort) <(git diff --name-only $(git merge-base HEAD origin/master) origin/master | sort)`.
3. `git merge --no-ff origin/master`.
4. When resolving conflicts, keep upstream's behavior and re-apply the fork's changes on top of it. Preserve in particular:
   - every `OPENMW_RENDERER_METAL` block, and the Metal-only rule in the top-level `CMakeLists.txt` (Metal is the default on Apple, OpenGL is rejected there);
   - the Metal sources and shader build rules (`components/CMakeLists.txt`, `files/shaders/CMakeLists.txt`, `apps/openmw/CMakeLists.txt`'s `metal-shaders` dependency);
   - the Metal toolchain step in `CI/before_install.macos.sh`;
   - the portal hooks in `renderingmanager.*`, `worldimp.*`, `scene.*`, `camera.cpp`, `physicssystem.*`, `npcanimation.cpp`.
   Upstream is gradually removing OSG (its `vsg/*` merge requests). When it moves code the Metal renderer depends on, adapt the Metal side to the new interface instead of restoring the old one.
5. Even without textual conflicts, check that upstream's changes still fit the Metal path. Look especially for new OpenGL-only calls on paths the Metal build runs (GL extension queries, `osg::GLExtensions`, `osgViewer` stats, OpenGL-only render passes), new shader uniforms the Metal renderer ignores, and changes to `LightManager`.
6. Build `openmw` and `components-tests` in `build-metal` and run the tests. Fix fallout in a follow-up commit, not inside the merge commit, unless the merge cannot build without it.
7. Never push unless asked.

## Runtime interaction

- Prefer the `openmw_*` MCP tools, or `scripts/openmw-agent.py` without them. They start an instance on an isolated profile that follows the rules below, run MWScript and Lua through the external console, take screenshots of the game's own frames and read its log. Stop instances when done. Do not capture the whole screen to see the game; it shows the user's other windows.
- Use the external console interface for runtime inspection and for sending MWScript or Lua commands. Do not open the in-game console or automate typing into it when the external interface can perform the action.
- Start the test instance with `OPENMW_CONSOLE_DIR` pointing to a fresh private temporary directory. Use `scripts/openmw-console.py` to send commands and read `output.log` for results, including asynchronous Lua output. See `docs/openmw-external-console.md` for usage and protocol details.
- An acknowledgement means the command was dispatched, not that it succeeded. Check output for results and errors; do not automatically replay timed-out commands.

## Isolated vanilla test profile

- For every runtime test, create a temporary configuration/profile and a separate temporary user-data directory for saves and screenshots. Keep the external console directory temporary as well.
- Launch with `--config` pointing to the temporary configuration directory and `--user-data` pointing to the temporary user-data directory. Use `replace=config` in the temporary `openmw.cfg` to skip the normal user configuration, and explicitly replace inherited `content`, `data`, `data-local`, `fallback-archive`, and `groundcover` lists as needed so mods cannot leak into the test.
- The app bundle's own `openmw.cfg` is always loaded first. It sets `data-local="?userdata?data"`, which resolves to the user's real `~/Library/Application Support/openmw/data` even with `--user-data`, so set `replace=data-local` and a temporary `data-local=` path. Do not use `replace=data`: it also drops the bundle's built-in `resources/vfs-mw` scripts.
- Enable exactly these three vanilla content files, in this order: `Morrowind.esm`, `Tribunal.esm`, `Bloodmoon.esm`. Use only the vanilla game data directory and the vanilla `Morrowind.bsa`, `Tribunal.bsa`, and `Bloodmoon.bsa` archives. Retain the engine's built-in resources and scripts needed for normal operation, including its Lua console handlers.
- The game writes `openmw.log` and `settings.cfg` to the `--config` directory. Check the log's `Adding data directory` and `Loading content file` lines to confirm the profile is isolated.
- Do not edit the user's normal OpenMW configuration, mod lists, settings, or saves. Do not load a modded save for a vanilla test. Remove temporary test directories after the test instance exits.
- In the Metal build, `OPENMW_OSG_STATS_FILE` records resource counts but no frame or GPU timings; use the in-game F3 overlay for those.

## Completing requests

- After finishing each user request, run the checks appropriate to the changes and commit the completed work with a descriptive commit message before sending the final response.
- Include any completed work still uncommitted from the preceding request. Review the diff before committing, preserve unrelated user work, and do not commit generated build artifacts, temporary profiles, saves, logs, or secrets.
- Report the commit hash and relevant validation in the final response. If a commit cannot be made, explain the blocker explicitly.
