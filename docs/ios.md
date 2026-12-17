# Building for iOS and iPadOS

The game has a native SDL/UIKit app target using the Metal renderer. iPhone and iPad
share this target (`UIDeviceFamily` 1 and 2); the deployment target is iOS 17 or newer.
The desktop launcher, editor, wizard and command-line tools must be built separately.

## Dependencies

Use CMake 3.21+, Ninja, Python 3.9+, and Xcode with the iOS SDK and the Metal Toolchain component:

```sh
xcodebuild -downloadComponent MetalToolchain
```

Build the normal OpenMW dependencies for **arm64 iOS**, or **arm64 iOS Simulator**,
into a persistent prefix. A macOS arm64 library is not an iOS arm64 library. Keep a
separate prefix for each platform. Every dependency must be built with a deployment
target no newer than the app's intended minimum; a newer SDK alone does not set that
minimum correctly for third-party build systems. OSG must be static, configured for iOS/GLES with
the usual image/serialization plugins; MyGUI must be static. SDL 2.26 or newer must
include UIKit, Metal and SDL2main. Use a Lua implementation that supports the custom
allocator; device LuaJIT must be built with JIT disabled for ordinary signed apps.
The engine still links OpenGLES for OSG, but draws the game with Metal.

The existing `openmw_ios` dependency builder can supply these prefixes; it is not
necessary to use its older OpenMW engine or its OpenGL translation renderer.
Shader translation libraries (glslang and SPIRV-Cross), Recast and yaml-cpp can be
built from the versions fetched by this repository. Dependency downloads require
network access on the first configure.

## Compile

```sh
CI/ios/build.sh /absolute/path/to/ios-deps/OS64 iphoneos
CI/ios/build.sh /absolute/path/to/ios-deps/SIMULATORARM64 iphonesimulator
```

The unsigned app is `build-iphoneos/bin/openmw.app` (or the simulator equivalent).
Set `OPENMW_IOS_BUILD_DIR` to choose another build directory. Additional arguments
are passed to CMake, including `FETCHCONTENT_SOURCE_DIR_*` overrides for existing
source checkouts. This does not modify the macOS `build-metal` directory.

For Xcode signing/debugging, use the same CMake options with `-G Xcode` in a fresh
build directory, set `CMAKE_XCODE_ATTRIBUTE_DEVELOPMENT_TEAM` to your team, and enable
`CMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED`. The bundle identifier defaults to
`org.openmw.OpenMW`. Do not redistribute copyrighted game data with the app.

The script embeds non-system dynamic dependencies as unsigned frameworks. Sign those
frameworks and the app with your development identity and provisioning profile before
device installation. Prefer static dependencies where available. For a direct CMake
or Xcode build, embed dependencies explicitly before the final signing step:

```sh
python3 scripts/ios-bundle-libraries.py /path/to/openmw.app /path/to/platform-prefix
```

An unsigned bundle is not installable on a device.

## Game files and configuration

The app exposes its Documents directory through Files/Finder sharing. Put your
legally obtained `Data Files` folder there. User configuration is under
`Documents/config/openmw`; bundled defaults and engine resources remain read-only.
Create `openmw.cfg` in that configuration directory:

```ini
data="?userconfig?../../Data Files"
content=Morrowind.esm
content=Tribunal.esm
content=Bloodmoon.esm
fallback-archive=Morrowind.bsa
fallback-archive=Tribunal.bsa
fallback-archive=Bloodmoon.bsa
```

The path token avoids hard-coding the app's changing sandbox UUID. Do not replace
the built-in engine resource directories. Saves, screenshots and local data are in
`Library/Application Support/openmw`; caches are in `Library/Caches/openmw`.

The app starts with the SwiftUI launcher from `apps/launcher/macos`, built into the
app: **Downloads** (LAN Vanilla/Modded downloads with Bonjour discovery; see
[Content server](content-server.md)), **Data Files** and **Settings**. **Launch OpenMW**
writes the configuration as on macOS and starts the engine in the same process. The
installation wizard, Display, Import and navigation mesh pages need separate executables
or desktop windows and stay macOS-only. For development, launching with the environment variable
`OPENMW_IOS_AUTOPLAY=1` (for example `xcrun devicectl device process launch
--environment-variables '{"OPENMW_IOS_AUTOPLAY":"1"}' …`) skips the launcher and
starts the installed profile directly. The left touch stick moves forward and
back with the default W and S keys, and its left and right turn the player (during gameplay; not in menus). The
right stick sends mouse motion for looking and pointing.
Tap **+** to add a keyboard or mouse action, then drag it into place while the
toolbar padlock is open. Long-press an action in this mode to remove it. The
layout is saved automatically. While a menu is open (or no game is running), only the **Menu** button shows; the other controls and the toolbar return with the game. Use the eye icon to hide or show the controls
and **FPS** to show or hide the frame rate. **Cheats** opens DaisyUtils Quick Cheats
when its DebugMode addon and scripts are enabled.

With a hardware keyboard, the ` key works as Escape, since iPad keyboards have
none. Shift+` still opens the console, and the in-game Escape menu has a
**Console** button below the main buttons.
While a hardware keyboard such as a Magic Keyboard is attached, the touch controls
and their toolbar are hidden; they return when it is detached.

A mouse or trackpad pointer is hidden during gameplay, and iPadOS locks it to the
game only while the game's window is full screen. In a smaller Stage Manager or
iPadOS window the pointer still turns the camera but can leave the window; the log
then says `The pointer cannot be locked …`. Each frame, `apps/openmw/ios/window.mm`
also resizes SDL's view back to its window if SDL has given it a stale size, which
otherwise left part of the screen black after a focus change; the log reports this as
`Resizing the game view …`.

The game follows the thermal state iOS reports (`apps/openmw/ios/thermal.mm`). At
*fair*, it caps the frame rate at 60. At *serious*, it caps it at 30 and renders at
80% resolution. At *critical*, it caps it at 30 and renders at 60% resolution. Once
the device cools down, the limits are lifted again. The video settings' frame rate
limit still applies whenever it is lower than these caps. Each change is written to
the log as `Thermal state …`.

**Render Resolution** on the launcher's Settings → Visuals → Shaders tab sets the
`[Video] resolution scale` setting. It renders the 3D scene at a lower resolution and
stretches it to fill the screen, while menus stay at full resolution. The thermal
steps above multiply this value.

Simulator compilation and runtime testing are separate from testing on an actual iPhone or iPad.

## Mac (Designed for iPad)

This destination runs the arm64 iOS app on an Apple Silicon Mac; it uses the
`iphoneos` dependency prefix and Metal library, not the simulator libraries or a
Mac Catalyst build. The Xcode target enables `SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD`.

```sh
CI/ios/build.sh /absolute/path/to/ios-deps/OS64 mac-designed-for-ipad
```

The unsigned iOS bundle is `build-mac-designed-for-ipad/bin/openmw.app`; the Mac
wrapper is `build-mac-designed-for-ipad/OpenMW.app`. Sign the inner iOS app and its
frameworks before launching the wrapper. In Xcode,
select the `openmw` scheme and **My Mac (Designed for iPad)**. Development execution
requires a valid Apple Development signing identity and a provisioning profile
that permits the destination Mac; the build script does not create credentials.
All dependencies must also support the iOS runtime supplied by the destination
macOS version. A successful build does not establish launch compatibility.

For development signing, choose a bundle identifier owned by your team (the default
`org.openmw.OpenMW` may already belong to another team):

```sh
cmake -S . -B build-ios-xcode -DOPENMW_IOS_BUNDLE_ID=com.example.openmw
xcodebuild -project build-ios-xcode/OpenMW.xcodeproj -scheme openmw \
    -destination 'platform=macOS,arch=arm64' -configuration RelWithDebInfo \
    -allowProvisioningUpdates CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic \
    DEVELOPMENT_TEAM=YOUR_TEAM_ID build
```

Embed the matching dependency frameworks and sign them before signing the final app.

The app requests `com.apple.developer.kernel.increased-memory-limit`
(`files/ios/openmw.entitlements`): exteriors with distant terrain and large mod setups
exceed the default per-app limit (about 5 GB on an iPad Air M4) and are killed by
iOS without a crash report. The App ID needs the **Increased Memory Limit**
capability; Xcode's automatic signing adds it when the entitlements file is used. When
signing a Ninja build by hand, use a provisioning profile that includes it and sign
with the profile's entitlements.

Flat iOS bundles use `engine-resources` for engine assets. A directory named
`resources` at the bundle root can make macOS codesign misidentify ordinary files
as nested code on a case-insensitive filesystem. Launch the Mac wrapper, rather
than opening the flat iOS bundle directly (which reports an incorrect executable
format). A valid launch still requires game data and a sandbox configuration.
