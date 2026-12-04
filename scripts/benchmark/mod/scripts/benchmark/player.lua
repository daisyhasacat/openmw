-- Moves the camera along the scenario's path and measures the time between frames with the real-time clock, which
-- works the same on every renderer.

local camera = require('openmw.camera')
local core = require('openmw.core')
local I = require('openmw.interfaces')
local self = require('openmw.self')
local types = require('openmw.types')
local ui = require('openmw.ui')
local util = require('openmw.util')

local report = require('scripts.benchmark.report')

local run = nil
local prepared = false

local function prepare()
    if prepared then
        return
    end
    prepared = true
    camera.setMode(camera.MODE.Static, true)
    camera.showCrosshair(false)
    if I.UI then
        -- Close the character creation dialog a new game opens with.
        I.UI.setMode()
        I.UI.setHudVisibility(false)
    end
    local switches = types.Player.CONTROL_SWITCH
    for _, switch in ipairs({ switches.Controls, switches.Looking, switches.Fighting, switches.Magic }) do
        types.Player.setControlSwitch(self, switch, false)
    end
end

local function vector(offset)
    return util.vector3(offset[1], offset[2], offset[3])
end

-- Yaw and pitch that look from `from` to `to`. Yaw 0 looks north (+Y), positive pitch looks down.
local function lookAt(from, to)
    local d = to - from
    local horizontal = math.sqrt(d.x * d.x + d.y * d.y)
    return math.atan2(d.x, d.y), -math.atan2(d.z, horizontal)
end

-- Camera position, yaw and pitch at progress p (0 to 1) along the path.
local function pose(path, anchor, p)
    if path.kind == 'orbit' then
        local center = anchor + util.vector3(0, 0, path.lookHeight or 0)
        local angle = 2 * math.pi * (path.turns or 1) * p
        local position = anchor
            + util.vector3(math.sin(angle) * path.radius, -math.cos(angle) * path.radius, path.height)
        local yaw, pitch = lookAt(position, center)
        return position, yaw, pitch
    elseif path.kind == 'pan' then
        return anchor + util.vector3(0, 0, path.height or 0), 2 * math.pi * (path.turns or 1) * p, path.pitch or 0
    elseif path.kind == 'line' then
        local from, to = vector(path.from), vector(path.to)
        local position = anchor + from + (to - from) * p
        local yaw = lookAt(from, to)
        return position, yaw, path.pitch or 0
    end
    error('Unknown camera path ' .. tostring(path.kind))
end

local function applyCamera(p)
    local position, yaw, pitch = pose(run.camera, run.anchor, p)
    camera.setStaticPosition(position)
    camera.setYaw(yaw)
    camera.setPitch(pitch)
    camera.setExtraYaw(0)
    camera.setExtraPitch(0)
end

local function percentile(sorted, q)
    if #sorted == 0 then
        return nil
    end
    local index = math.min(#sorted, math.max(1, math.ceil(q * #sorted)))
    return sorted[index]
end

local function finish(now)
    local frames = run.frames
    local sorted = {}
    local total = 0
    for i, value in ipairs(frames) do
        sorted[i] = value
        total = total + value
    end
    table.sort(sorted)

    local weather = nil
    if self.cell and (self.cell.isExterior or self.cell:hasTag('QuasiExterior')) then
        local current = core.weather.getCurrent(self.cell)
        weather = current and current.recordId or nil
    end

    report.frames(run.name, run.run, frames)
    report.record('result', {
        name = run.name,
        run = run.run,
        frames = #frames,
        seconds = now - run.measureStart,
        meanMs = #frames > 0 and total / #frames or nil,
        medianMs = percentile(sorted, 0.5),
        p95Ms = percentile(sorted, 0.95),
        p99Ms = percentile(sorted, 0.99),
        maxMs = sorted[#sorted],
        fps = #frames / (now - run.measureStart),
        warmupFrames = run.warmupFrames,
        warmupMaxMs = run.warmupMaxMs,
        cell = self.cell and self.cell.name or nil,
        screen = { ui.screenSize().x, ui.screenSize().y },
        -- Any open menu is drawn over the scene; this should be nil.
        uiMode = I.UI and I.UI.getMode() or nil,
        weather = weather,
    })
    local name = run.name
    run = nil
    core.sendGlobalEvent('BenchmarkFinished', { name = name })
end

local function onFrame()
    if not run then
        return
    end
    local now = core.getRealTime()
    local frameMs = run.last and (now - run.last) * 1000 or nil
    run.last = now

    -- Keep the player alive wherever the scenario puts them.
    local health = types.Actor.stats.dynamic.health(self)
    if health.current < health.base then
        health.current = health.base
    end

    if not run.measureStart then
        applyCamera(0)
        if frameMs then
            run.warmupFrames = run.warmupFrames + 1
            -- The first frames include loading the scenario's cells.
            run.warmupMaxMs = math.max(run.warmupMaxMs, frameMs)
        end
        if now - run.start >= run.warmup then
            run.measureStart = now
        end
        return
    end

    if frameMs then
        table.insert(run.frames, frameMs)
    end
    local elapsed = now - run.measureStart
    if elapsed >= run.duration then
        finish(now)
        return
    end
    applyCamera(elapsed / run.duration)
end

return {
    engineHandlers = {
        onFrame = onFrame,
    },
    eventHandlers = {
        BenchmarkStart = function(data)
            prepare()
            run = {
                name = data.name,
                run = data.run,
                anchor = data.anchor,
                camera = data.camera,
                warmup = data.warmup,
                duration = data.duration,
                start = core.getRealTime(),
                last = nil,
                measureStart = nil,
                frames = {},
                warmupFrames = 0,
                warmupMaxMs = 0,
            }
        end,
    },
}
