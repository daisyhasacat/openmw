-- Stages each scenario: weather, time of day, the player's position and spawned creatures. The player script then
-- moves the camera and measures, and reports back when it is done.

local core = require('openmw.core')
local types = require('openmw.types')
local util = require('openmw.util')
local world = require('openmw.world')

local config = require('scripts.benchmark.config')
local report = require('scripts.benchmark.report')
local scenarios = require('scripts.benchmark.scenarios')

local cellSize = 8192

local queue = nil
local position = 0
local firstUpdate = nil
local waitingForPlayer = false
local quitAt = nil
local spawned = {}

local function fail(message)
    report.record('error', { message = message })
end

local function buildQueue()
    local byName = {}
    for _, scenario in ipairs(scenarios) do
        byName[scenario.name] = scenario
    end
    local selected = {}
    if config.scenarios then
        for _, name in ipairs(config.scenarios) do
            if byName[name] then
                table.insert(selected, byName[name])
            else
                fail('Unknown scenario: ' .. name)
            end
        end
    else
        selected = scenarios
    end
    local result = {}
    for _, scenario in ipairs(selected) do
        local missing = {}
        for _, file in ipairs(scenario.requires or {}) do
            if not core.contentFiles.has(file) then
                table.insert(missing, file)
            end
        end
        if #missing > 0 then
            report.record('skipped', { name = scenario.name, missing = missing })
            goto continue
        end
        for run = 1, config.repeats do
            table.insert(result, { scenario = scenario, run = run })
        end
        ::continue::
    end
    return result
end

local function resolveExterior(names, offset)
    local wanted = {}
    for _, name in ipairs(names) do
        wanted[name] = true
    end
    local count, sumX, sumY = 0, 0, 0
    for _, cell in ipairs(world.cells) do
        if cell.isExterior and wanted[cell.name] then
            count = count + 1
            sumX = sumX + cell.gridX + 0.5
            sumY = sumY + cell.gridY + 0.5
        end
    end
    if count == 0 then
        error('No exterior cell named ' .. table.concat(names, ', '))
    end
    local x, y = sumX / count * cellSize, sumY / count * cellSize
    if offset then
        x, y = x + offset[1], y + offset[2]
    end
    local cell = world.getExteriorCell(math.floor(x / cellSize), math.floor(y / cellSize))
    local z = core.land.getHeightAt(util.vector3(x, y, 0), cell)
    -- Keep the camera above the water where the anchor is on the sea floor.
    if cell.waterLevel and z < cell.waterLevel then
        z = cell.waterLevel
    end
    return { cell = cell, position = util.vector3(x, y, z), cellCount = count }
end

local function resolveInterior(name)
    local cell = world.getCellByName(name)
    local objects = cell:getAll(types.Light)
    if #objects == 0 then
        objects = cell:getAll()
    end
    if #objects == 0 then
        error('Cell ' .. name .. ' is empty')
    end
    local sum = util.vector3(0, 0, 0)
    for _, object in ipairs(objects) do
        sum = sum + object.position
    end
    return { cell = cell, position = sum / #objects, cellCount = 1 }
end

local function resolve(scenario)
    if scenario.place.exterior then
        return resolveExterior(scenario.place.exterior, scenario.place.offset)
    end
    return resolveInterior(scenario.place.interior)
end

local function removeSpawned()
    for _, object in ipairs(spawned) do
        if object:isValid() and object.count > 0 then
            object:remove()
        end
    end
    spawned = {}
end

local function spawn(spec, place)
    local records = {}
    for _, id in ipairs(spec.records) do
        if types.Creature.records[id] then
            table.insert(records, id)
        end
    end
    if #records == 0 then
        error('None of the spawn records exist')
    end
    for i = 1, spec.count do
        local angle = 2 * math.pi * i / spec.count
        -- Alternate between two rings so that the creatures do not stand in a single line.
        local radius = (i % 2 == 0) and spec.radius or spec.distance
        local offset = util.vector3(math.cos(angle) * radius, math.sin(angle) * radius, 0)
        local object = world.createObject(records[(i - 1) % #records + 1])
        object:teleport(place.cell, place.position + offset + util.vector3(0, 0, 50), { onGround = true })
        table.insert(spawned, object)
    end
end

local function startNext()
    removeSpawned()
    position = position + 1
    local entry = queue[position]
    if not entry then
        report.record('done', { runs = #queue })
        if config.quit then
            quitAt = core.getRealTime() + 1
        end
        return
    end

    local scenario = entry.scenario
    local player = world.players[1]
    local ok, place = pcall(resolve, scenario)
    if not ok then
        fail(scenario.name .. ': ' .. tostring(place))
        startNext()
        return
    end

    world.mwscript.getGlobalVariables(player).gamehour = scenario.hour or 13

    if scenario.weather and place.cell.region then
        local record = core.weather.records[scenario.weather]
        if record then
            -- Weather for a region the player is not in is applied when the player arrives, without a transition.
            core.weather.changeWeather(place.cell.region, record)
        else
            fail(scenario.name .. ': unknown weather ' .. scenario.weather)
        end
    end

    player:teleport(place.cell, place.position + util.vector3(0, 0, 50), { onGround = true })

    if scenario.spawn then
        local spawnOk, message = pcall(spawn, scenario.spawn, place)
        if not spawnOk then
            fail(scenario.name .. ': ' .. tostring(message))
        end
    end

    report.record('scenario', {
        name = scenario.name,
        run = entry.run,
        description = scenario.description,
        cell = place.cell.name,
        cellId = place.cell.id,
        cells = place.cellCount,
        anchor = { place.position.x, place.position.y, place.position.z },
        hour = scenario.hour or 13,
        weather = scenario.weather,
        spawned = #spawned,
    })

    waitingForPlayer = true
    player:sendEvent('BenchmarkStart', {
        name = scenario.name,
        run = entry.run,
        anchor = place.position,
        camera = scenario.camera,
        warmup = config.warmup,
        duration = config.duration,
    })
end

local function onUpdate()
    local now = core.getRealTime()
    if quitAt then
        if now >= quitAt then
            quitAt = nil
            core.quit()
        end
        return
    end
    if queue or not world.players[1] then
        return
    end
    firstUpdate = firstUpdate or now
    if now - firstUpdate < config.startDelay then
        return
    end

    queue = buildQueue()
    local names = {}
    for _, scenario in ipairs(scenarios) do
        table.insert(names, scenario.name)
    end
    report.record('meta', {
        apiRevision = core.API_REVISION,
        available = names,
        repeats = config.repeats,
        warmup = config.warmup,
        duration = config.duration,
        runs = #queue,
    })
    -- Keep the sun and the sky where the scenario puts them.
    world.setGameTimeScale(0)
    startNext()
end

return {
    engineHandlers = {
        onUpdate = onUpdate,
    },
    eventHandlers = {
        BenchmarkFinished = function()
            if waitingForPlayer then
                waitingForPlayer = false
                startNext()
            end
        end,
    },
}
