# Seamless portal implementation audit

The current engine does **not** implement seamless traversal between arbitrary
cells/worldspaces. Rendering a destination preview is not destination activation.
This document records actual integration points and the remaining engine work;
it is not a claim that the acceptance criteria have been met.

## Existing integration and constraints

| Subsystem | Actual entry points | Current constraint |
| --- | --- | --- |
| Simulation | `MWWorld::World::doPhysics`, `moveObject`; `MWPhysics::PhysicsSystem::stepSimulation`, `moveActors`; `MWPhysics::Actor` | Upright actor collision bodies; retained cross-world contexts have separate physics systems, with only the active context simulated. Portal handling happens after movement rather than splitting the collision sweep at the exact crossing time. |
| Camera | `MWRender::Camera::updatePosition`, `calculateTrackedPosition`, `instantTransition`; first-person nodes in `NpcAnimation` | Eye mapping and environment selection follow the camera independently of actor ownership. Third-person casts split and transform at the opening, but both parts still use the active physics context; obstruction in retained worlds needs context-specific queries. |
| Scene lifecycle | `MWWorld::Scene::changeToInteriorCell`, `changeToExteriorCell`, `changeCellGrid`, `loadCell`, `unloadCell`, `changePlayerCell` | Interior change unloads all active cells, updates navigator bounds, blocks in a loading scope and fades. Exterior change also uses a grid centered on a single current worldspace. These paths cannot provide the requested continuity. |
| Resource preload | `MWWorld::CellPreloader`, `Scene::preloadCell`, `preloadTerrain` | Caches meshes/terrain resources; it does not activate collision, physics actors, scripts, navigation or an independent environmental state. Completion is not proof that a destination can support an actor. |
| Navigation | `DetourNavigator::Navigator::updateBounds`, `NavigatorImpl`, navmesh manager | Each retained context has its own navigator and worldspace bounds. Multiple simultaneously simulated spaces and portal pathfinding are not implemented. |
| Rendering | `MWRender::Portals`, `PortalView`, `DestinationScene`; OSG RTT cameras; `Metal::SceneRenderer` | RTT views and clipping exist. Destination previews insert isolated render geometry and a terrain grid, not gameplay entities. Recursion is disabled by excluding `Mask_Portal` from RTT traversal. Preview construction is synchronous. |
| Animation | `Portals::updateStraddlers`, `PortalObjectView`, `PortalBodyClip`; `NpcAnimation`, `Animation` | Same-cell upright pairs reuse a single animated node for two clipped cull traversals. First-person straddling is explicitly excluded. Wrappers are recreated each frame. Cross-cell animation lifecycle is not retained. |
| Projectiles | `MWWorld::ProjectileManager`, `MWPhysics::Projectile`, projectile sweeps in physics | Projectiles do not pass through portals. They need portal intersection in the same collision sweep, before ordinary hits, with transformed remaining time and velocity. |
| Lua | `initCameraPackage`, `camera.setPortal`, `removePortal`, example `I.Portals` | Engine portal API exposes yaw-only frames. Example persists definitions through script save/load. No general persistent per-entity portal occupancy exists. |
| Audio/weather | `MWSound::SoundManager::setListenerPosDir`, `updateSounds`, `updateListener`; `MWWorld::WeatherManager`, `MWRender::SkyManager` | One listener and live environment. No portal-space acoustic paths, transformed secondary emitters, or independent live destination weather simulations. |

## Changes implemented in this iteration

- `SceneUtil::PortalTransform` shares double-precision rigid position, direction,
  pose and inverse view mappings. Quaternion frames support tilted planes in the
  math layer and reject invalid inputs. Existing yaw rendering and movement use
  this shared mapping. This does **not** expose arbitrary orientations to actor
  physics or the Lua portal API yet.
- Crossing detection handles stopping exactly on the entrance plane and the next
  negative sweep without depending on a prior positive distance. Motion ending
  on the plane retains source ownership; zero movement cannot trigger a crossing.
- Legacy player traversal no longer adds an eight-unit exit displacement or
  imposes a half-second global cooldown. Directional plane crossing controls
  ownership, allowing immediate return without a time-based lockout.
- Legacy player traversal restores the camera's yaw/pitch relative to its previous
  view instead of accepting the ordinary cell-change camera orientation.
- Automated tests cover tilted frame inversion, pose/velocity preservation,
  invalid inputs, inverse render/simulation mappings, exact-plane stops,
  immediate reverse sweeps, high-speed sweeps, body fit and repeated round trips.

## First-person eye crossing follow-up

First-person camera mapping is evaluated from the animated eye independently of
body traversal. It applies to visible walk-through entrances, including one-way
portals; a reciprocal endpoint is not required for entering. The aperture test
uses an eye-height anchor at the actor's horizontal position, so a feet-to-eye
diagonal cannot incorrectly reject an eye that has crossed inside the opening.
Mesh apertures use their triangles as well as their bounding rectangle.

Third-person cameras retain their horizontal trailing offset, lower to head level
near the opening, and regain their orbit height as the eye clears the plane. Camera
collision casts split at the portal and map the remaining segment into the other
space. Both segments still query the active physics context; complete obstruction
handling across retained worlds needs context-specific queries. Reciprocal endpoints
support an eye remaining behind after the body crosses.
Cell visibility, environment and sky selection follow the eye's cell. First-person
equipment retains its camera-relative pose through a view-space correction.

Camera tests cover eye/body ordering, reversal, aperture rejection, the eye-height
anchor, height continuity across body transfer, perspective and equipment matrices.
When validating these changes, rebuild the executable being launched: source commits
alone do not update `build-metal/OpenMW.app/Contents/MacOS/openmw`. A stale executable
can continue exhibiting the old camera behavior even when these tests pass.

The rebuilt executable passed 30 portal math, transform and object-view tests.
An isolated vanilla runtime check in Balmora, Guild of Mages used the external
console to place a one-way opening between the stationary actor and animated eye.
The actor remained at X = -253.5 while the rendered view's inverse mapped the eye
to destination X = 746.548, confirming eye transfer before actor ownership transfer.
The test exited with status 0 and its temporary profile was removed. This verifies
the rendered view transform; it is not a visual acceptance test of every portal
placement, surrounding wall, or mod configuration.

## Retained cross-world cells

Walk-through cross-world portal endpoints now request a retained `World::PortalContext`.
Each context owns its `Scene`, `PhysicsSystem`, navigator and projectile manager.
The destination interior, or exterior collision grid, is fully inserted before
traversal and navigation's required tiles are awaited. Preparation uses a silent
loading listener; it runs when the portal is opened, not during the crossing.
**Preparation is currently synchronous and can stall that frame.** This is not
asynchronous streaming and does not guarantee a stall-free portal creation.

Crossing transfers the existing player collision body between schedulers, swaps
the active context and updates cell environment state without a fade, cell loader
or navigation wait. An unready destination rejects crossing on the source side
instead of falling back to ordinary travel. The source remains resident for the
return trip. Removing all referencing portals releases its inactive context;
ordinary travel and game reset also clean up retained contexts. Engine shutdown
releases resources without calling already-destroyed GUI/mechanics managers.

Inactive contexts retain render models, actors, collision and navigation data,
but their mechanics, local scripts, Lua scene membership and sounds are suspended.
The portal renderer keeps its isolated static destination preview, with the
retained context's live actor models added through cull-only views. Continuous simulation of both worlds, cross-world
straddlers, portal audio and asynchronous activation remain separate work. Remote
portals within the same exterior worldspace that lie outside the active grid do
not yet get an independent retained context; crossing is blocked until resident.

Runtime verification uses a private vanilla profile and the external console.
The Balmora Guild of Mages to Vos test loaded the Vos grid before crossing and
logged prepared-cell entry in both directions without loading/unloading cells
at those crossings. The transfer test used `tcl` to isolate cell lifecycle from
portal-floor placement and locked mouse-look. Removing the pair, ordinary travel
with a retained destination present, and shutdown with a retained destination
all completed without frame errors; the final test process exited with status 0.
The selected 48 portal/render/input regression tests also passed. This validates
the retained transfer path, not the remaining visual/streaming acceptance criteria
above.

## Retained actors and cross-cell body halves

Destination previews now visit retained actor models, including actors in the
prepared exterior grid. Their existing animation states advance once per frame,
with skeleton updates performed explicitly while their owning cell root is hidden.
The retained render path restores actor masks and active skinning because ordinary
actor-distance processing uses the player's unrelated world coordinates. Mechanics,
AI, and remote root-motion integration remain suspended.

Reciprocal rectangular walk-through pairs now split the third-person player model
across retained cells. Source halves stay in the live scene; mapped halves are
routed into the remote destination view (or live scene when appropriate). The
visual split tests the collision center against the opening rather than requiring
all collision extents to fit; collision traversal still performs its own fit checks.
This keeps limbs and equipment extending across the boundary visible. Both halves
share one skeleton and animation state. First-person still uses hands/equipment,
not a separate full third-person body.

Validation: private vanilla Vos-to-Guild screenshots show a stopped, straddling
third-person character from straight and oblique views. Crossing into the Guild,
removing the pair and shutdown completed without frame errors (exit status 0).
A regression test checks complementary half planes and matching view-space poses
at large exterior coordinates. The prior remote NPC animation checks also remain.

## Required next engine changes, in dependency order

1. Extend the retained context identity (cell/worldspace plus context) to physics,
   ray casts, navigation and projectiles. Never activate two overlapping interiors
   in the current unqualified collision world. Use independent collision worlds
   (retained cross-world contexts now do this) or filter every broadphase query by simulation space, including contact tests,
   water, heightfields, camera casts, spells and AI visibility.
2. Make the retained destination contexts asynchronous and reference-counted.
   Separate resource readiness, collision readiness, script/entity readiness and
   render readiness. Retain source and destination while any camera/body overlaps.
   The source plane must remain a physical barrier until destination collision is
   ready; an unready destination must not invoke a teleport fallback.
3. Move crossing into the physics integrator: find the earliest portal or obstacle
   in each sweep, integrate to that time, map the full body/velocity state, then
   simulate the remaining interval in the destination context. Keep persistent
   per-entity ownership/overlap state with spatial tolerance, never a time delay.
   Apply the same integrator contract to projectiles and supported movable objects.
4. Add a portal-specific ownership transfer in `Scene`, separate from ordinary
   cell travel. Retain the entity's physics object, animation/skeleton, controller
   and script identities; do not call the fade/loading/teleported/land-reset path.
   Make the active-world grid and navigation updates context-aware first.
5. Retain visual straddler handles across frames and ownership transfer. Move the
   authoritative animated node between space roots only after updating both clips;
   never clone or update a second skeleton. Cover first-person equipment and
   camera-before-body/body-before-camera cases. Transform cached camera poses and
   portal-aware obstruction rays without resetting orbit/offset smoothing.
6. Expose validated full transforms and traversal filters in Lua. Add persistence
   for portal definitions, entity ownership and overlaps; reconstruct contexts
   safely on load and invalidate pending streaming work on portal removal.
7. Integrate independent destination weather/lighting and acoustic paths with the
   same transforms, then add bounded recursive views and visibility-prioritized
   streaming. Recursion must have a hard per-view depth and render-target budget.

## Verification and acceptance status

The engine and tests must be built after every implementation change. Current
unit coverage verifies mathematical invariants, not a complete gameplay system.
The requested two-world live acceptance scene has not been verified in this
iteration. Full cross-world traversal, simultaneous destination physics, NPC and
projectile crossing, general camera-plane ownership, first-person straddling, arbitrary
body orientations, portal audio, asynchronous context activation and recursive
rendering are **still unsupported**. Prepared cross-world portals avoid the ordinary loading/fade path, but the
remaining simulation and visual limitations prevent claiming full seamless traversal.
