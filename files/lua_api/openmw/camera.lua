---
-- Controls camera.
-- @context player
-- @module camera
-- @usage local camera = require('openmw.camera')

---
-- Camera mode; see @{openmw.camera#MODE} for possible values
-- @type Mode

---
-- @type MODE Camera modes.
-- @field #Mode Static Camera doesn't track player; player inputs doesn't affect camera; use `setStaticPosition` to move the camera.
-- @field #Mode FirstPerson First person mode.
-- @field #Mode ThirdPerson Third person mode; player character turns to the view direction.
-- @field #Mode Vanity Similar to Preview; camera slowly moves around the player.
-- @field #Mode Preview Third person mode, but player character doesn't turn to the view direction.

---
-- Camera modes.
-- @field [parent=#camera] #MODE MODE

---
-- Return the current @{openmw.camera#MODE}.
-- @function [parent=#camera] getMode
-- @return #Mode

---
-- Return the mode the camera will switch to after the end of the current animation. Can be nil.
-- @function [parent=#camera] getQueuedMode
-- @return #Mode

---
-- Change @{openmw.camera#MODE}; if the second (optional, true by default) argument is set to false, the switching can be delayed (see `getQueuedMode`).
-- @function [parent=#camera] setMode
-- @param #Mode mode
-- @param #boolean force

---
-- If set to true then after switching from Preview to ThirdPerson the player character turns to the camera view direction. Otherwise, the camera turns to the character view direction.
-- @function [parent=#camera] allowCharacterDeferredRotation
-- @param #boolean boolValue

---
-- Show/hide the crosshair.
-- @function [parent=#camera] showCrosshair
-- @param #boolean boolValue

---
-- Current position of the tracked object (the characters head if there is no animation).
-- @function [parent=#camera] getTrackedPosition
-- @return openmw.util#Vector3

---
-- Current position of the camera.
-- @function [parent=#camera] getPosition
-- @return openmw.util#Vector3

---
-- Camera pitch angle (radians) without taking extraPitch into account.
-- Full pitch is `getPitch()+getExtraPitch()`.
-- @function [parent=#camera] getPitch
-- @return #number

---
-- Force the pitch angle to the given value (radians); player input on this axis is ignored in this frame.
-- @function [parent=#camera] setPitch
-- @param #number value

---
-- Camera yaw angle (radians) without taking extraYaw into account.
-- Full yaw is `getYaw()+getExtraYaw()`.
-- @function [parent=#camera] getYaw
-- @return #number

---
-- Force the yaw angle to the given value (radians); player input on this axis is ignored in this frame.
-- @function [parent=#camera] setYaw
-- @param #number value

---
-- Get the camera roll angle (radians).
-- @function [parent=#camera] getRoll
-- @return #number

---
-- Set the camera roll angle (radians).
-- @function [parent=#camera] setRoll
-- @param #number value

---
-- Additional summand for the pitch angle that is not affected by player input.
-- Full pitch is `getPitch()+getExtraPitch()`.
-- @function [parent=#camera] getExtraPitch
-- @return #number

---
-- Additional summand for the pitch angle; useful for camera shaking effects.
-- Setting extra pitch doesn't block player input.
-- Full pitch is `getPitch()+getExtraPitch()`.
-- @function [parent=#camera] setExtraPitch
-- @param #number value

---
-- Additional summand for the yaw angle that is not affected by player input.
-- Full yaw is `getYaw()+getExtraYaw()`.
-- @function [parent=#camera] getExtraYaw
-- @return #number

---
-- Additional summand for the yaw angle; useful for camera shaking effects.
-- Full yaw is `getYaw()+getExtraYaw()`.
-- @function [parent=#camera] setExtraYaw
-- @param #number value

---
-- Additional summand for the roll angle that is not affected by player input.
-- Full yaw is `getRoll()+getExtraRoll()`.
-- @function [parent=#camera] getExtraRoll
-- @return #number

---
-- Additional summand for the roll angle; useful for camera shaking effects.
-- Full roll is `getRoll()+getExtraRoll()`.
-- @function [parent=#camera] setExtraRoll
-- @param #number value

---
-- Applies an offset to the cameras projection matrix, measured in pixels.
-- Small offsets of up to roughly 2 pixels are safe, large offsets are only for debugging and will cause visual glitches.
-- @function [parent=#camera] setProjectionOffset
-- @param openmw.util#Vector2 offset

---
-- The offset applied to the cameras projection matrix, in pixels.
-- @function [parent=#camera] getProjectionOffset
-- @return openmw.util#Vector2

---
-- Set the camera position; can be used only if camera is in Static mode.
-- @function [parent=#camera] setStaticPosition
-- @param openmw.util#Vector3 pos

---
-- The offset between the characters head and the camera in first person mode (3d vector).
-- @function [parent=#camera] getFirstPersonOffset
-- @return openmw.util#Vector3

---
-- Set the offset between the characters head and the camera in first person mode (3d vector).
-- @function [parent=#camera] setFirstPersonOffset
-- @param openmw.util#Vector3 offset

---
-- Preferred offset between the tracked position (see `getTrackedPosition`) and the camera focal point (the center of the screen) in third person mode.
-- See `setFocalPreferredOffset`.
-- @function [parent=#camera] getFocalPreferredOffset
-- @return openmw.util#Vector2

---
-- Set the preferred offset between the tracked position (see `getTrackedPosition`) and the camera focal point (the center of the screen) in third person mode.
-- The offset is a 2d vector (X, Y) where X is horizontal (to the right from the character) and Y component is vertical (upward).
-- The real offset can differ from the preferred one during smooth transition or if blocked by an obstacle.
-- Smooth transition happens by default every time the preferred offset changes. Use `instantTransition()` to skip the current transition.
-- @function [parent=#camera] setFocalPreferredOffset
-- @param openmw.util#Vector2 offset

---
-- The actual distance between the camera and the character in third person mode; can differ from the preferred one if there is an obstacle.
-- @function [parent=#camera] getThirdPersonDistance
-- @return #number

---
-- Set preferred distance between the camera and the character in third person mode.
-- @function [parent=#camera] setPreferredThirdPersonDistance
-- @param #number distance

---
-- The current speed coefficient of focal point (the center of the screen in third person mode) smooth transition.
-- @function [parent=#camera] getFocalTransitionSpeed
-- @return #number

---
-- Set the speed coefficient of focal point (the center of the screen in third person mode) smooth transition.
-- Smooth transition happens by default every time the preferred offset changes. Use `instantTransition()` to skip the current transition.
-- @function [parent=#camera] setFocalTransitionSpeed
-- Set the speed coefficient
-- @param #number speed

---
-- Make instant the current transition of camera focal point and the current deferred rotation (see `allowCharacterDeferredRotation`).
-- @function [parent=#camera] instantTransition

--- Get the current camera collision type (see @{openmw.nearby#COLLISION_TYPE}).
-- @function [parent=#camera] getCollisionType
-- @return #number

--- Set the camera collision type (see @{openmw.nearby#COLLISION_TYPE}).
-- @function [parent=#camera] setCollisionType
-- @param #number collisionType

--- Return the base field of view vertical angle in radians
-- @function [parent=#camera] getBaseFieldOfView
-- @return #number

--- Return the current field of view vertical angle in radians
-- @function [parent=#camera] getFieldOfView
-- @return #number

--- Set the field of view
-- @function [parent=#camera] setFieldOfView
-- @param #number fov Field of view vertical angle in radians

--- Return the base view distance.
-- @function [parent=#camera] getBaseViewDistance
-- @return #number

--- Return the current view distance.
-- @function [parent=#camera] getViewDistance
-- @return #number

--- Set the view distance.
--- Takes effect on the next frame.
-- @function [parent=#camera] setViewDistance
-- @param #number distance View distance in game units

--- Get the world to local transform for the camera.
-- @function [parent=#camera] getViewTransform
-- @return openmw.util#Transform

--- Get a vector from the camera to the world for the given point in the viewport.
-- (0, 0) is the top left corner of the screen.
-- @function [parent=#camera] viewportToWorldVector
-- @param openmw.util#Vector2 normalizedScreenPos
-- @return openmw.util#Vector3

--- Get a vector from the world to the viewport for the given point in the world space.
-- (0, 0) is the top left corner of the screen.
-- The z component of the return value holds the distance from the camera to the position, in world space
-- @function [parent=#camera] worldToViewportVector
-- @param openmw.util#Vector3 worldPos
-- @return openmw.util#Vector3

--- Returns the result of the last internal focus query.
-- Updated by the crosshair, telekinesis checks and GUI mode.
-- Out-of-reach targets keep the hit but lose hitObject.
-- Cleared when a game is loaded.
-- @function [parent=#camera] getFocusRay
-- @return openmw.nearby#RayCastingResult
-- @usage local target = camera.getFocusRay().hitObject

return nil

---
-- Create or replace a one-sided world portal, identified by a mod-namespaced string.
-- Positions are world coordinates in `cell` and `destinationCell`. Both default
-- to the player's cell (destinationCell defaults to cell when supplied).
-- Same-cell and active exterior destinations show the live scene. Other destinations use an isolated
-- geometry preview: object meshes and a 3x3 terrain grid for exterior destinations.
-- This preview does not activate destination scripts or physics, simulate actors,
-- or render remote water. Lamps, ambient light, fog, minimum interior brightness,
-- and Night Eye use the live rendering path. Exterior sky follows the current
-- weather profile and game time, rather than independently simulated regional weather.
-- Object positions are captured when setPortal is called; call again to refresh them.
-- With surfaceObject, the object's frontmost planar mesh face becomes the aperture;
-- its triangles determine both the visible outline and native traversal, including holes.
-- Use an upright, non-animated flat mesh with its face perpendicular to local +Y.
-- The object scale controls aperture size. Yaw becomes an offset from object yaw
-- (math.pi selects the back face). Tilted objects are rejected. Alpha textures do not
-- define the outline; model the circle/oval in geometry. The surface is lifted 0.1 world
-- units to avoid depth fighting. Use a mesh without collision for walk-through portals.
-- Object bindings capture the transform at this call; call again after moving/scaling
-- either object. Binding overrides position, size and cell. destinationSurfaceObject
-- similarly overrides destination/destinationCell, with destinationYaw as a relative offset.
-- Without a surface object, the rectangle is centered at `position`, is upright, and faces local +Y.
-- Yaw is in radians and follows `util.transform.rotateZ` (clockwise about +Z).
-- Looking through maps the eye to the destination with a half-turn between frames.
-- Changes are applied after the Lua update. At most 16 portals may be active.
-- Definitions survive cell unload; entrances in the player's cell and active exterior
-- neighbours are visible and traversable. They are cleared with the game and are not saved. Recreate them
-- after loading. A reverse view requires a second portal.
-- Set walkThrough=true for engine-managed player crossing immediately after physics.
-- Position, facing, and inertial velocity are transformed at the exit. Crossing uses
-- the player's collision-box half-height and a short cooldown to avoid bouncing back.
-- Experimental continuous=true enables same-cell rectangular portal pairs. Create
-- a reciprocal definition with swapped positions and yaws and continuous=true on both.
-- Bodies must fit both openings. Movement transforms without an exit offset or cooldown,
-- and rendered objects overlapping the plane are clipped and drawn at both openings.
-- The protruding swept volume is checked against destination collision geometry.
-- This mode does not cut solid walls or provide a second collision body for a stationary
-- straddler; projectiles, ray queries, audio and cross-cell continuity are not supported.
-- By default portals are visual only; scripts may implement custom traversal with
-- a global GameObject:teleport call. Ordinary walkThrough only transports the player
-- and does not check destination clearance.
-- Multiview stereo and recursive views are unsupported.
-- @function [parent=#camera] setPortal
-- @param #string id Unique identifier, e.g. 'my_mod.portal_a'.
-- @param #PortalOptions options

---
-- @type PortalOptions
-- @field openmw.core#GameObject surfaceObject Optional flat mesh object for the entrance aperture.
-- @field openmw.core#GameObject destinationSurfaceObject Optional flat mesh object for the exit frame.
-- @field openmw.util#Vector3 position Center of the entrance (required unless surfaceObject is supplied).
-- @field openmw.util#Vector3 destination Center of the exit in destinationCell (required unless destinationSurfaceObject is supplied).
-- @field openmw.core#Cell cell Entrance cell (default: player's cell).
-- @field openmw.core#Cell destinationCell Exit cell (default: entrance cell).
-- @field #boolean walkThrough Enable native player traversal (default false).
-- @field #boolean continuous Experimental same-cell continuous traversal; implies walkThrough (default false).
-- @field #number yaw Entrance yaw (default 0).
-- @field #number destinationYaw Exit yaw (default 0).
-- @field openmw.util#Vector2 size Positive width and height in world units (required unless surfaceObject is supplied).

---
-- Remove a portal. Does nothing if the identifier does not exist.
-- @function [parent=#camera] removePortal
-- @param #string id
