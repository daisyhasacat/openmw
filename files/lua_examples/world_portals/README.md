# World portals

Add this directory as a data directory and enable `world_portals.omwscripts`
with a build containing the portal API. For example, add to `openmw.cfg`:

```
data="/absolute/path/to/openmw/files/lua_examples/world_portals"
content=world_portals.omwscripts
```

- **F8** places the first endpoint 180 units in front of the camera.
- **F9** places the second endpoint. You can travel to another cell first.
- **F10** removes both endpoints.
- **F11** toggles native traversal (the default) and the scripted Lua example.

Placement follows the camera, including third-person orbit views. Move or look
elsewhere before placing the second endpoint; overlapping endpoints are rejected.
The first endpoint alone does not render an opening.

Once both endpoints exist, walk through the front of either portal to emerge
from the other. Position and facing are transformed. Endpoints survive travel
between cells, so you can return through the reverse portal. The example saves endpoint definitions and restores them after loading. Place openings in free space; portals do
not carve holes in walls or test destination clearance.

## API

The rendering API is `openmw.camera.setPortal(id, options)` and
`openmw.camera.removePortal(id)` in player scripts. Use namespaced IDs to avoid
collisions with other mods. In addition to `position`, `yaw`, `destination`,
`destinationYaw`, and `size`, the options accept:

- `cell`: the entrance's Cell object (default: the player's cell).
- `destinationCell`: the exit's Cell object (default: the entrance cell).
- `walkThrough`: enable engine-managed player crossing (default: `false`).

For exteriors, positions determine the precise cell within the supplied cell's
worldspace. Each endpoint can have its own size.

Native traversal runs directly after player physics, without a Lua teleport event.
It sweeps a point at the player's collision-box half-height through the opening,
transforms position, facing, and inertia, and uses normal engine cell loading.
A short cooldown prevents immediate return crossings. Loading a destination can
still pause the game; this is not seamless background world streaming.

With native traversal disabled, the example demonstrates a waist-point sweep
and global Lua teleport event instead. The camera API itself is visual-only when
`walkThrough` is false. Other actors, projectiles, interaction rays, and audio do
not pass through in either mode.

## Bind a portal to a flat object

In a player script, bind either side to an existing object:

```lua
local I = require('openmw.interfaces')
I.Portals.bindObject('oval', 1, entranceObject)
I.Portals.bindObject('oval', 2, exitObject)
-- Optional fourth argument: yaw relative to the object, e.g. math.pi for its back face.
```

The frontmost flat mesh face supplies the exact opening, including a round or oval
outline and any holes. Object scale controls size. Use an upright, static mesh with
a flat face perpendicular to local +Y and **no collision** if it should be walkable.
Texture transparency does not cut out an opening. The existing object remains in
the world; the portal surface is drawn 0.1 units in front of its face.
Tilted objects and meshes without a suitable planar face are rejected.

The example follows object position, yaw, scale and cell changes, removes the pair
while an object is unavailable or disabled, and saves the object references.
Bound pairs always use native traversal, even when F11 selects the Lua example,
so crossing uses the actual triangles. `setZOffset` only affects unbound sides.
Use `I.Portals.set('oval', 1, { surfaceObject = false })` to detach an endpoint,
then set its position, yaw and size normally. F8/F9 also replace a binding.

The equivalent camera API is:

```lua
camera.setPortal('my_mod.oval', {
    surfaceObject = entranceObject,
    destinationSurfaceObject = exitObject,
    yaw = 0,
    destinationYaw = 0,
    walkThrough = true,
})
```

These options override the corresponding position and cell; `surfaceObject` also
overrides `size`. Either endpoint may still use an ordinary position/yaw frame.
The camera API captures objects when called; call it again to refresh a changed
transform. The example's automatic refresh rebuilds destination previews, so
continuously moving portal objects can be expensive. Animated/deforming meshes
are unsupported, and differing aperture sizes do not resize the player.

## Destination views

Same-cell and active exterior destinations show the live scene. Other destinations
use an isolated geometry
preview built when the portal is set, avoiding overlapping interior coordinates
and avoiding activation of remote scripts or physics. Exterior previews include
a 3×3 grid of object meshes and terrain around the exit.

Remote views use destination lamps, ambient/directional lighting, and fog, with
minimum interior brightness and Night Eye applied as in the live scene. Exterior
previews include animated sky, clouds, sun, stars, and moons using the current
weather profile and game time; distant regional weather is not simulated separately.

Remote previews are **not a second simulated world**: actors and water are absent,
and object positions remain a snapshot. Replace the portal to refresh changed
objects or lights. Preview creation
can take time for large cells. Native and scripted traversal both enter the real
cell, where normal rendering and simulation resume.

Rendering uses a 1024×1024 view per visible entrance, with a maximum of 16
registered entrances, including those in other cells. Geometry is clipped at the
exit plane. Portal surfaces are excluded from portal views, reflections, maps,
picking, and shadows. Multiview stereo is not supported. Water uses its simple
rendering path inside same-cell portal views.

## Manual checks

- Compare a lit interior through a remote portal with the same room after entering:
  lamps should stay lit on successive frames, and minimum interior brightness and
  Night Eye should affect both views consistently.
- Look from a dark interior into a daylight exterior, and reverse the pair:
  the entrance lighting should not replace the destination lighting.

- Place F8 in one interior, travel through a normal door, and place F9 in another.
  Confirm the entrance shows destination geometry, not the source interior.
- Cross in both directions; verify the destination cell, position, and yaw.
- Repeat with interior/exterior and distant exterior/exterior pairs.
- Move sideways and rotate the camera: the view should have correct parallax.
- Cross at an angle and while jumping; native traversal should rotate inertia.
- Try the back of a portal and paths outside its edges: neither should transport.
- Toggle F11 and repeat cross-cell travel using the Lua example.
- Revisit a source cell through a normal door: its endpoint should reappear.
- Replace endpoints, remove them with F10, and load a save: no stale surfaces
  should remain. Portals must not recursively traverse the scene.

- Bind a round or oval non-colliding mesh at each endpoint. Check that the portal
  covers the mesh face and crossing outside its outline does not teleport.
- Move, yaw-rotate, scale, disable/re-enable, and save/load the bound objects;
  verify that both directions update and F8/F9 can replace them with rectangles.

## Metal renderer

This branch also renders portal surfaces through Metal's render-to-texture path.
The Metal world shaders project the destination texture onto the opening and
apply exit-plane and straddling-body clipping. Remote previews pass their lighting
and fog to Metal independently of the entrance cell. The renderer retains its
reversed depth mapping, including near-plane coverage for portal surfaces.

The import was checked with the Metal build, portal math tests, and GLSL-to-MSL
translation tests. Same-cell portal appearance and camera-based example placement were verified in a
vanilla runtime test. Cross-cell appearance and traversal in Metal remain unverified.
The existing experimental limitations described above still apply.
