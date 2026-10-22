local camera = require('openmw.camera')
local core = require('openmw.core')
local input = require('openmw.input')
local nearby = require('openmw.nearby')
local self = require('openmw.self')
local ui = require('openmw.ui')
local util = require('openmw.util')

local defaultSize = util.vector2(128, 180)
local voffset = 40

local nativeTraversal = true
local cooldown = 0
local previous, previousCell

-- portalPairs[name] = {
--     [1] = portal,
--     [2] = portal,
-- }
--
-- portal = {
--     cell = cell,
--     position = vector3,
--     yaw = number,
--     size = vector2,
--     surfaceObject = GameObject or nil, -- upright flat mesh; overrides cell/position/size
-- }

local portalPairs = {}
local currentPair = 'default'
local activeObjects = {}

local function syncBoundObjects()
    local objects = {}
    for _, pair in pairs(activeObjects) do
        for _, object in pairs(pair) do
            objects[object.id] = object
        end
    end
    core.sendGlobalEvent('WorldPortals_objects', { actor = self.object, objects = objects })
end

----------------------------------------------------------------
-- Helpers
----------------------------------------------------------------

local function sameSpace(a, b)
    return a == b
        or (a and b and a.isExterior and b.isExterior
            and a.worldSpaceId == b.worldSpaceId)
end

local function frame(p)
    return util.transform.move(p.position)
        * util.transform.rotateZ(p.yaw)
end

local function portalId(pairName, index)
    return ('example.world_portals.%s.%d'):format(pairName, index)
end

local function getPair(name)
    name = name or currentPair

    if not portalPairs[name] then
        portalPairs[name] = {}
    end

    return portalPairs[name]
end

----------------------------------------------------------------
-- Rendering / native traversal
----------------------------------------------------------------

local function removePairFromCamera(name)
    camera.removePortal(portalId(name, 1))
    camera.removePortal(portalId(name, 2))
end

local function surfaceState(object)
    if not object or not object:isValid() or not object.cell or object.count == 0 then
        return nil
    end
    return {
        position = object.position,
        forward = object.rotation * util.vector3(0, 1, 0),
        up = object.rotation * util.vector3(0, 0, 1),
        scale = object.scale, cell = object.cell,
    }
end

local function portalObjectData(object, yawOffset)
    local box = object:getBoundingBox()
    -- Object faces use local +X while portal frames face local +Y.
    local yaw = object.rotation:getYaw() + math.pi / 2 + (yawOffset or 0)
    -- Project the world-aligned bounding box onto the portal's horizontal axis.
    local width = 2 * (math.abs(math.cos(yaw)) * box.halfSize.x
        + math.abs(math.sin(yaw)) * box.halfSize.y)
    assert(width > 0 and box.halfSize.z > 0, 'Portal object must have a nonempty bounding box')
    return {
        cell = object.cell,
        position = box.center,
        yaw = yaw,
        size = util.vector2(width, box.halfSize.z * 2),
    }
end

local function openPair(name)
    local pair = portalPairs[name]

    removePairFromCamera(name)
    activeObjects[name] = nil

    if not pair or not pair[1] or not pair[2] then
        syncBoundObjects()
        return
    end

    local available = true
    for _, p in ipairs(pair) do
        p.surfaceState = surfaceState(p.surfaceObject)
        if p.surfaceObject and not p.surfaceState then
            available = false
        end
    end
    if not available then
        syncBoundObjects()
        return
    end

    for i, p in ipairs(pair) do
        local exit = pair[3 - i]
        local entranceData = p.surfaceObject and portalObjectData(p.surfaceObject, p.yaw) or p
        local exitData = exit.surfaceObject and portalObjectData(exit.surfaceObject, exit.yaw) or exit

        camera.setPortal(portalId(name, i), {
            cell = entranceData.cell,

            position =
                entranceData.position
                + util.vector3(0, 0, p.surfaceObject and 0 or voffset),

            yaw = entranceData.yaw,

            destinationCell = exitData.cell,

            destination =
                exitData.position
                + util.vector3(0, 0, exit.surfaceObject and 0 or voffset),

            destinationYaw = exitData.yaw,

            size = entranceData.size or defaultSize,

            walkThrough = nativeTraversal or p.surfaceObject ~= nil or exit.surfaceObject ~= nil,
            continuous = entranceData.cell == exitData.cell
                and (nativeTraversal or p.surfaceObject ~= nil or exit.surfaceObject ~= nil),
        })
    end

    activeObjects[name] = { pair[1].surfaceObject, pair[2].surfaceObject }
    syncBoundObjects()
end

local function openAllPairs()
    for name in pairs(portalPairs) do
        openPair(name)
    end
end

----------------------------------------------------------------
-- Portal modification
----------------------------------------------------------------

local function setPortal(pairName, index, data)
    assert(type(pairName) == 'string',
        'Portal pair name must be a string')

    assert(index == 1 or index == 2,
        'Portal index must be 1 or 2')

    local pair = getPair(pairName)

    if data == nil then
        pair[index] = nil
        openPair(pairName)
        return
    end

    local old = pair[index]

    pair[index] = {
        surfaceObject = data.surfaceObject ~= false and
            (data.surfaceObject or (old and old.surfaceObject)) or nil,

        cell = data.cell
            or (old and old.cell)
            or self.cell,

        position = data.position
            or (old and old.position)
            or self.position,

        yaw = data.yaw
            or (old and old.yaw)
            or 0,

        size = data.size
            or (old and old.size)
            or defaultSize,
    }

    previous, previousCell = nil, nil
    cooldown = 0.5

    openPair(pairName)
end

local function setPortalTransform(pairName, side, position, yaw, size, cell)
    pairName = pairName or currentPair

    assert(type(pairName) == 'string',
        'Portal pair name must be a string')

    assert(side == 1 or side == 2,
        'Portal side must be 1 or 2')

    local pair = getPair(pairName)
    local portal = pair[side]

    if portal then
        if position ~= nil then
            portal.position = position
        end

        if yaw ~= nil then
            portal.yaw = yaw
        end

        if size ~= nil then
            portal.size = size
        end

        if cell ~= nil then
            portal.cell = cell
        end
    else
        assert(position ~= nil,
            'Position is required when creating a new portal side')

        assert(yaw ~= nil,
            'Yaw is required when creating a new portal side')

        portal = {
            cell = cell or self.cell,
            position = position,
            yaw = yaw,
            size = size or defaultSize,
        }

        pair[side] = portal
    end

    previous, previousCell = nil, nil
    cooldown = 0.5

    openPair(pairName)

    return portal
end

local function placePortal(index)
    -- Place in the view, including when the camera is orbiting independently of the player.
    local yaw = camera.getYaw() + camera.getExtraYaw()
    local forward = util.transform.rotateZ(yaw) * util.vector3(0, 1, 0)
    local target = camera.getPosition() + forward * 180
    -- Upright walk-through openings need their sill at foot level, not at
    -- camera height minus half the opening height. Otherwise the body-fit
    -- check correctly blocks the feet until the player jumps.
    local feet = util.vector3(target.x, target.y, self.position.z)
    local ground = nearby.castRay(feet + util.vector3(0, 0, defaultSize.y / 2),
        feet - util.vector3(0, 0, defaultSize.y), {
            collisionType = nearby.COLLISION_TYPE.World + nearby.COLLISION_TYPE.HeightMap,
        })
    if ground.hit and ground.hitNormal.z > 0.5 then
        feet = ground.hitPos
    end
    local position = feet + util.vector3(0, 0, defaultSize.y / 2)
    local pair = getPair(currentPair)
    local other = pair[3 - index]
    if other and not other.surfaceObject and sameSpace(other.cell, self.cell)
        and (other.position + util.vector3(0, 0, voffset) - position):length() < defaultSize.x then
        ui.showMessage('Portal endpoints overlap. Move or look elsewhere before placing the other endpoint.')
        return
    end

    setPortal(currentPair, index, {
        surfaceObject = false,
        cell = self.cell,
        -- openPair applies the configurable vertical offset to both endpoints.
        position = position - util.vector3(0, 0, voffset),
        yaw = yaw + math.pi,
        size = defaultSize,
    })

    local complete = pair[1] ~= nil and pair[2] ~= nil
    ui.showMessage(('Portal %d placed in pair "%s". %s'):format(index, currentPair,
        complete and 'Pair open.' or 'Place the other endpoint to open the pair.'))
end

----------------------------------------------------------------
-- Pair management
----------------------------------------------------------------

local function clearPair(name)
    name = name or currentPair

    activeObjects[name] = nil
    syncBoundObjects()
    removePairFromCamera(name)
    portalPairs[name] = nil

    previous, previousCell = nil, nil
    cooldown = 0
end

local function clearAll(loading)
    for name in pairs(portalPairs) do
        removePairFromCamera(name)
    end

    portalPairs = {}
    activeObjects = {}
    if not loading then
        syncBoundObjects()
    end

    previous, previousCell = nil, nil
    cooldown = 0
end

local function setCurrentPortalPair(name)
    assert(type(name) == 'string',
        'Portal pair name must be a string')

    currentPair = name

    -- Ensure the pair exists.
    getPair(name)

    previous, previousCell = nil, nil
    cooldown = 0.5

    return getPair(name)
end

----------------------------------------------------------------
-- Lua traversal
----------------------------------------------------------------

local function update(dt)
    -- Refresh both directions when either bound object changes its world transform.
    for name, pair in pairs(portalPairs) do
        local changed = false
        for _, p in pairs(pair) do
            local object = p.surfaceObject
            if object then
                local state = surfaceState(object)
                local old = p.surfaceState
                if (state == nil) ~= (old == nil) or (state and (not old
                    or state.position ~= old.position or state.forward ~= old.forward or state.up ~= old.up
                    or state.scale ~= old.scale or state.cell ~= old.cell)) then
                    p.surfaceState = state
                    changed = true
                end
            end
        end
        if changed then
            openPair(name)
        end
    end
    local current = self.position
    local cell = self.cell

    cooldown = math.max(0, cooldown - dt)

    if not nativeTraversal
        and previous
        and sameSpace(previousCell, cell)
        and cooldown == 0
    then
        local offset = util.vector3(0, 0, 60)
        local crossed = false

        for _, pair in pairs(portalPairs) do
            if pair[1] and pair[2] then
                for i, p in ipairs(pair) do
                    if not p.surfaceObject and not pair[3 - i].surfaceObject and sameSpace(p.cell, cell) then
                        local inverse = frame(p):inverse()

                        local a =
                            inverse * (previous + offset)

                        local b =
                            inverse * (current + offset)

                        if a.y > 0 and b.y <= 0 then
                            local hit =
                                a
                                + (b - a)
                                * (a.y / (a.y - b.y))

                            local portalSize =
                                p.size or defaultSize

                            if math.abs(hit.x) < portalSize.x / 2
                                and math.abs(hit.z) < portalSize.y / 2
                            then
                                local exit = pair[3 - i]

                                local warp =
                                    frame(exit)
                                    * util.transform.rotateZ(math.pi)
                                    * inverse

                                local normal =
                                    util.transform.rotateZ(exit.yaw)
                                    * util.vector3(0, 1, 0)

                                core.sendGlobalEvent(
                                    'WorldPortals_cross',
                                    {
                                        actor = self.object,

                                        cellId =
                                            exit.cell.id,

                                        position =
                                            warp * current
                                            + normal * 8,

                                        rotation =
                                            util.transform.rotateZ(
                                                exit.yaw
                                                + math.pi
                                                - p.yaw
                                            )
                                            * self.rotation,
                                    }
                                )

                                cooldown = 0.5
                                crossed = true
                                break
                            end
                        end
                    end
                end
            end

            if crossed then
                break
            end
        end
    end

    previous = current
    previousCell = cell
end

----------------------------------------------------------------
-- Save / load
----------------------------------------------------------------

local function savePortal(p)
    if not p then
        return nil
    end

    local portalSize = p.size or defaultSize

    return {
        surfaceObject = p.surfaceObject,
        cellId = p.cell.id,

        position = {
            x = p.position.x,
            y = p.position.y,
            z = p.position.z,
        },

        yaw = p.yaw,

        size = {
            x = portalSize.x,
            y = portalSize.y,
        },
    }
end

local function loadPortal(data)
    if not data then
        return nil
    end

    local cell = core.getCell(data.cellId)

    if not cell then
        return nil
    end

    local portalSize = defaultSize

    if data.size then
        portalSize = util.vector2(
            data.size.x,
            data.size.y
        )
    end

    return {
        surfaceObject = data.surfaceObject,
        cell = cell,

        position = util.vector3(
            data.position.x,
            data.position.y,
            data.position.z
        ),

        yaw = data.yaw,

        size = portalSize,
    }
end

local function onSave()
    local savedPairs = {}

    for name, pair in pairs(portalPairs) do
        savedPairs[name] = {
            [1] = savePortal(pair[1]),
            [2] = savePortal(pair[2]),
        }
    end

    return {
        version = 3,

        currentPair = currentPair,

        nativeTraversal = nativeTraversal,

        voffset = voffset,

        pairs = savedPairs,
    }
end

local function onLoad(data)
    -- Remove anything left over from the previous game state.
    clearAll(true)

    if not data then
        currentPair = 'default'
        syncBoundObjects()
        return
    end

    currentPair = data.currentPair or 'default'

    if data.nativeTraversal ~= nil then
        nativeTraversal = data.nativeTraversal
    end

    if data.voffset ~= nil then
        voffset = data.voffset
    end

    for name, savedPair in pairs(data.pairs or {}) do
        portalPairs[name] = {
            [1] = loadPortal(savedPair[1]),
            [2] = loadPortal(savedPair[2]),
        }
    end

    previous, previousCell = nil, nil
    cooldown = 0.5

    openAllPairs()
    syncBoundObjects()
end

----------------------------------------------------------------
-- Interface
----------------------------------------------------------------

local PortalInterface = {}

function PortalInterface.get(pairName, index)
    pairName = pairName or currentPair

    local pair = portalPairs[pairName]

    if not pair then
        return nil
    end

    if index then
        return pair[index]
    end

    return pair
end

function PortalInterface.set(pairName, index, data)
    pairName = pairName or currentPair
    setPortal(pairName, index, data)
end

-- The object's world bounding box supplies the portal center and size.
-- yaw is relative to the object's yaw plus the 90-degree face correction.
-- Set surfaceObject=false through set() to detach a side.
function PortalInterface.bindObject(pairName, index, object, yaw)
    assert(object and object:isValid(), 'A valid surface object is required')
    setPortal(pairName or currentPair, index, {
        surfaceObject = object,
        yaw = yaw or 0,
    })
end

function PortalInterface.setZOffset(z)
    voffset = z
    openAllPairs()
end

function PortalInterface.clear(pairName)
    clearPair(pairName or currentPair)
end

function PortalInterface.refresh(pairName)
    openPair(pairName or currentPair)
end

function PortalInterface.getCurrentPortalPair()
    return currentPair
end

function PortalInterface.setCurrentPortalPair(name)
    return setCurrentPortalPair(name)
end

function PortalInterface.getAll()
    return portalPairs
end

-- Sets position, yaw, size and/or cell for one side of one portal pair.
--
-- Any nil argument is left unchanged if the portal already exists.
--
-- Example:
--
-- I.Portals.setPortalTransform(
--     'blue',
--     1,
--     util.vector3(100, 200, 300),
--     math.rad(90),
--     util.vector2(256, 400)
-- )
--
-- Change only size:
--
-- I.Portals.setPortalTransform(
--     'blue',
--     1,
--     nil,
--     nil,
--     util.vector2(512, 512)
-- )
function PortalInterface.setPortalTransform(
    pairName,
    side,
    position,
    yaw,
    size,
    cell
)
    return setPortalTransform(
        pairName,
        side,
        position,
        yaw,
        size,
        cell
    )
end

----------------------------------------------------------------
-- Script
----------------------------------------------------------------

return {
    interfaceName = 'Portals',

    interface = PortalInterface,

    engineHandlers = {
        onUpdate = update,

        onSave = onSave,

        onLoad = onLoad,

        onTeleported = function()
            previous, previousCell = nil, nil
            cooldown = 0.5
        end,

        onKeyPress = function(key)
            if key.code == input.KEY.F8 then
                placePortal(1)

            elseif key.code == input.KEY.F9 then
                placePortal(2)

            elseif key.code == input.KEY.F10 then
                clearPair(currentPair)

            elseif key.code == input.KEY.F11 then
                nativeTraversal = not nativeTraversal

                previous, previousCell = nil, nil
                cooldown = 0.5

                openAllPairs()

                ui.showMessage(
                    nativeTraversal
                        and 'Portals: native traversal'
                        or 'Portals: Lua traversal'
                )
            end
        end,
    },
}
