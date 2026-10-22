local world = require('openmw.world')
local hiddenObjects = {}

local function restoreObjects()
    for id, entry in pairs(hiddenObjects) do
        if entry.restore and entry.object:isValid() then
            if entry.object.cell and entry.object.count > 0 then
                entry.object.enabled = entry.enabled
            end
            hiddenObjects[id] = nil
        end
    end
end

return {
engineHandlers = {
    onUpdate = restoreObjects,
    onSave = function() return hiddenObjects end,
    onLoad = function(data) hiddenObjects = data or {} end,
},
eventHandlers = {
    WorldPortals_objects = function(data)
        if data.actor ~= world.players[1] then return end
        for id, entry in pairs(hiddenObjects) do
            entry.restore = data.objects[id] == nil
        end
        for id, object in pairs(data.objects) do
            if object:isValid() and object.cell and object.count > 0 then
                if not hiddenObjects[id] then
                    hiddenObjects[id] = { object = object, enabled = object.enabled }
                end
                hiddenObjects[id].restore = false
                object.enabled = false
            end
        end
        restoreObjects()
    end,
    WorldPortals_cross = function(data)
        local player = world.players[1]
        if data.actor ~= player then return end
      --  player:teleport(world.getCellById(data.cellId), data.position, {rotation = data.rotation, onGround = false})
    end,
}}
