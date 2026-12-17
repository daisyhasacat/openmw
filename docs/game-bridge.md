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
| 3    | POSE    | `f32 position[3]; f32 yaw`                |
| 4    | RELEASE | none                                      |

OpenMW to client:

| type | name   | payload                                                        |
| ---- | ------ | -------------------------------------------------------------- |
| 0x81 | STATE  | `u32 generation; u32 worldspace; f32 position[3]; f32 yaw`     |
| 0x82 | REGION | `u64 id; u32 generation; u32 ntris; f32 xyz[9 * ntris]`        |

- REQUEST asks for the collision triangles in a box, as `openmw.nearby.getCollisionTriangles`
  gives them: whole triangles of world geometry, terrain and doors (not actors) that touch the box,
  from the cells loaded now. Each axis may span at most 8192 units; a box that does not qualify is
  answered with no triangles and a warning in the log. A newer request with the same id replaces a
  queued one. Up to four requests are answered per frame, in order, as REGION with the same id.
- STATE is sent when the client connects during a game and whenever the active cells or the
  worldspace change, with a new generation: the loaded collision has changed, so the client should
  ask again for the regions it holds. `worldspace` is a 32-bit FNV-1a hash of the player cell's
  worldspace id; `position` and `yaw` are the player's.
- POSE moves the player (feet position and z rotation). The first one turns off the player's
  collision, so OpenMW's physics neither pushes nor drops it; RELEASE or disconnecting turns it
  back on. Moving the player streams cells as usual.

Nothing is answered outside a running game; requests wait until one runs.
