# Seamless portal implementation audit

The current engine does **not** implement seamless traversal between arbitrary
cells/worldspaces. Rendering a destination preview is not destination activation.
This document records actual integration points and the remaining engine work;
it is not a claim that the acceptance criteria have been met.

## Existing integration and constraints

| Subsystem | Actual entry points | Current constraint |
| --- | --- | --- |
| Simulation | `MWWorld::World::doPhysics`, `moveObject`; `MWPhysics::PhysicsSystem::stepSimulation`, `moveActors`; `MWPhysics::Actor` | Upright actor collision bodies, one physics coordinate space; portal handling currently happens after movement rather than splitting the collision sweep at the exact crossing time. |
| Camera | `MWRender::Camera::updatePosition`, `calculateTrackedPosition`, `instantTransition`; first-person nodes in `NpcAnimation` | Third-person obstruction casts use the ordinary world's physics. A portal-aware camera must split those casts and maintain which side contains the eye independently of actor ownership. |
| Scene lifecycle | `MWWorld::Scene::changeToInteriorCell`, `changeToExteriorCell`, `changeCellGrid`, `loadCell`, `unloadCell`, `changePlayerCell` | Interior change unloads all active cells, updates navigator bounds, blocks in a loading scope and fades. Exterior change also uses a grid centered on a single current worldspace. These paths cannot provide the requested continuity. |
| Resource preload | `MWWorld::CellPreloader`, `Scene::preloadCell`, `preloadTerrain` | Caches meshes/terrain resources; it does not activate collision, physics actors, scripts, navigation or an independent environmental state. Completion is not proof that a destination can support an actor. |
| Navigation | `DetourNavigator::Navigator::updateBounds`, `NavigatorImpl`, navmesh manager | Bounds include one worldspace identifier. Overlapping interior coordinates cannot safely share an unqualified spatial index. |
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

For paired same-cell continuous portals, the first-person view now maps through
an opening when the eye and owning body lie on opposite sides. This is evaluated
after the animated camera node updates, independently of body traversal. It also
handles the eye remaining behind after the body crosses, and immediately backing
out. The first-person equipment subgraph cancels this view-space change to retain
its camera-relative pose. Unit tests cover eye/body ordering, aperture rejection,
perspective and equipment matrix continuity. Live visual validation is still
required; third-person camera obstruction rays and cross-cell eye ownership are
not implemented by this change.

## Required next engine changes, in dependency order

1. Introduce a simulation-space identity (cell/worldspace plus context) for physics,
   ray casts, navigation and projectiles. Never activate two overlapping interiors
   in the current unqualified collision world. Use independent collision worlds
   or filter every broadphase query by simulation space, including contact tests,
   water, heightfields, camera casts, spells and AI visibility.
2. Add asynchronously prepared, reference-counted destination activation contexts.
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
rendering are **still unsupported**. The ordinary cross-cell portal path still
has loading/fade/teleport lifecycle behavior and must not be described as seamless.
