# Game bridge

A local socket through which another program reads the collision around OpenMW's player and moves
the player. It was written for the A Hat in Time port (`hatintime-android`, `runtime/src/hat_bridge.c`
and `docs/openmw-bridge.md` there), which plays Hat Kid in Morrowind's world: the port owns her
movement, OpenMW streams the cells around her and supplies their collision.

`apps/openmw/bridge.cpp`. It starts when `OPENMW_BRIDGE_SOCKET` names a Unix socket path (Unix-like
systems only). OpenMW listens there, takes one client at a time, and polls the socket on the main
thread once per frame, after the Lua synchronized update and before the world update.

## Protocol

Each message is a header `{ u32 type; u32 size; }` and `size` bytes, little-endian. Coordinates are
OpenMW's world units; rotations are radians. Unknown messages are skipped.

Client to OpenMW:

| type | name    | payload                                   |
| ---- | ------- | ----------------------------------------- |
| 1    | HELLO   | `u32 version` (1)                         |
| 2    | REQUEST | `u64 id; f32 min[3]; f32 max[3]`          |
| 3    | POSE    | `f32 position[3]; f32 yaw; u32 teleports` |
| 4    | RELEASE | none                                      |
| 5    | HIT     | `f32 centre[3]; f32 radius; f32 damage`   |
| 6    | DIED    | none                                      |

OpenMW to client:

| type | name   | payload                                                        |
| ---- | ------ | -------------------------------------------------------------- |
| 0x81 | STATE  | `u32 generation; u32 worldspace; f32 position[3]; f32 yaw; f32 water; u32 flags; u32 teleports` |
| 0x82 | REGION | `u64 id; u32 generation; u32 ntris; f32 xyz[9 * ntris]`        |
| 0x83 | KEY    | `u32 scancode; u32 down`                                       |
| 0x84 | MOUSE  | `u32 kind; i32 a; i32 b`                                       |
| 0x85 | PAD    | `u8 connected, lt, rt, pad; u16 buttons, pad; i16 lx, ly, rx, ry` |
| 0x86 | HURT   | `f32 health`                                                   |
| 0x87 | VIEW   | `u32 width; u32 height`                                        |

- VIEW gives the size in pixels that OpenMW draws its 3D scene at (its drawable, reduced by
  `resolution scale` in `[Video]`), when the client connects and whenever it changes, so that the
  client can draw its frames at the same size: frames of another size are scaled to the window. A
  lower resolution scale makes both OpenMW and the client draw fewer pixels.
- REQUEST asks for the collision triangles in a box, as `openmw.nearby.getCollisionTriangles`
  gives them: whole triangles of world geometry, terrain and doors (not actors) that touch the box,
  from the cells loaded now. Each axis may span at most 8192 units; a box that does not qualify is
  answered with no triangles and a warning in the log. A newer request with the same id replaces a
  queued one. Up to four requests are answered per frame, in order, as REGION with the same id.
- STATE is sent when the client connects during a game and whenever the active cells or the
  worldspace change, with a new generation: the loaded collision has changed, so the client should
  ask again for the regions it holds. `worldspace` is a 32-bit FNV-1a hash of the player cell's
  worldspace id; `position` and `yaw` are the player's; `water` is the height of the player cell's
  water (-1 in exteriors, as OpenMW draws it), or NaN if the cell has none; `flags` bit 0 is set
  when the cell is outdoors (an exterior or a quasi-exterior); `teleports` counts the times OpenMW
  moved the player itself while the client was moving it (see POSE). Clients that read only the
  first 24, 28 or 32 bytes still work.
- POSE moves the player (feet position and z rotation). The first one turns off the player's
  collision, so OpenMW's physics neither pushes nor drops it, and the player starts following the
  client's character: its health is held 10000 above its maximum, so that no blow kills it, and
  each frame what it lost (from weapons, spells, anything) is sent as HURT and put back; its breath
  is kept full (its head is under water whenever the character swims). RELEASE or disconnecting
  turns collision back on and gives back the health the player had. Moving the player streams
  cells as usual. When something else moves the player more than 64 units from the last pose (a
  door, a script, `coc`), OpenMW counts a teleport and sends STATE at once; POSEs carrying an older
  `teleports` are dropped, as they would undo the move, so the client should anchor its character
  again at STATE's position. POSEs of 16 bytes are always applied.
- While the client's frames are shown, `OPENMW_BRIDGE_ACTIVATE` (an SDL scancode, default 8, E)
  also activates what the character faces, as Morrowind's activation does what the crosshair
  points at: the first object with a tooltip (a door, an actor, a container) that a ray of the
  activation distance (plus 32) from 50 units above the player's feet hits, trying its facing,
  then 0.2 radians further to either side up to 1.2. The key still goes to the client.
- While following, OpenMW plays Morrowind's water sounds for the character, whose own water (see the
  client's documentation) is silent: `DefaultLandWater` when the player's feet go 20 units under the
  cell's water, then `Swim Left` and `Swim Right` in turn every 0.7 seconds while it moves.
- HIT is the character's attack, sent while it follows the player: every living actor within `radius`
  of `centre` (other than the player) takes `damage` health as a melee hit by the player
  (`LuaManager::onHit`, so the combat scripts handle it: the victim fights back or flees, and a crime
  is reported as for the player's own assault), and becomes the HUD's enemy. Radius above 1000 or
  damage at or below 0 is ignored.
- DIED says the character died and its game brought it back: every actor fighting the player
  stops (`MechanicsManager::stopCombat`), so it is not killed again at once.

Nothing is answered outside a running game; requests wait until one runs.

## Frames

While the client moves the player, it may also show its own picture of the character in the player's
place. It writes frames to `<socket path>.frames`, a file it maps shared, and OpenMW maps it read-only and
checks it every frame. The file starts with a header (little-endian, 4096 bytes reserved):

```c
struct {
    u32 magic;          // 0x31464B48, "HKF1"
    u32 width, height;
    u32 stride;         // bytes per row
    u32 latest;         // the slot of the newest complete frame
    u32 sequence;       // frames published so far; 0 while there are none
    u32 reserved[2];
    struct {
        u32 sequence;
        f32 position[3]; // the camera it was drawn from
        f32 heading;     // z rotation: 0 faces +y, increasing clockwise
        f32 pitch;       // radians, up positive
        f32 roll;
        f32 fovY;        // vertical field of view, degrees
        f32 subject[3];  // the point whose depth the picture has; NaN if none
    } slots[3];
};
```

Then three images, `stride * height` bytes each, from byte 4096 on: BGRA, 8 bits per channel, colour
premultiplied by alpha, top row first. The client writes a slot other than `latest`, then sets `latest`
and `sequence`. It replaces the file (by renaming a new one over it) when the size changes.

For each new frame OpenMW puts its camera in static mode at that camera, overrides the field of view,
hides the player's model and draws the image over the 3D scene, under the GUI
(`Metal::Renderer::setOverlay`; the Metal renderer only). RELEASE or disconnecting puts the first-person
camera, the field of view and the player back. The whole picture is taken to be at the depth of `subject`:
where the scene is nearer to the camera than that point, the scene shows instead. The client places the
point at the character's centre, moved toward the camera by about the character's radius, so that what is
in front of the character hides it and the ground it stands on does not.

## Input

While frames are shown, OpenMW's keyboard, mouse and gamepad drive the client's character instead of
OpenMW's player: an SDL event filter takes the events before OpenMW's input manager sees them and sends
them on. They stay with OpenMW while a menu or window is open (`WindowManager::isGuiMode`), except
the release of a key or mouse button that was sent down, so nothing stays held in the client; and
the console key (`` ` ``), Escape (OpenMW's menu) and Command shortcuts always stay with OpenMW.
When forwarding stops, every key and button still down is released. While a menu is open the
player's own health is back (see POSE), as the game may be saved there.

- KEY: a USB HID scancode (SDL's `SDL_Scancode`), 1 for down, 0 for up. Key repeats are not sent.
- MOUSE: kind 0 is relative movement `a, b` (pixels, y down), summed over the frame and sent once per
  frame; kind 1 is button `a` (1 left, 2 right, 3 middle) with `b` 1 for down, 0 for up; kind 2 is the
  wheel, `a` in steps of 120 (positive away from the user).
- PAD: the first game controller in XInput's layout: `buttons` as `XINPUT_GAMEPAD_*`, triggers 0-255,
  sticks with y up. Sent when a controller event changes it.

`OPENMW_BRIDGE_INPUT="seconds:down|up:scancode;seconds:move:dx,dy;..."` pushes scripted key events
and mouse movements into SDL's queue, timed from when forwarding starts, for testing without a person
at the keyboard and mouse; they take the same path as real ones.
