-- Writes benchmark records to the log as `BENCH|<kind>|<payload>` lines, which openmw-benchmark.py reads back.

local function encode(value)
    local t = type(value)
    if t == 'nil' then
        return 'null'
    elseif t == 'boolean' then
        return value and 'true' or 'false'
    elseif t == 'number' then
        if value ~= value or value == math.huge or value == -math.huge then
            return 'null'
        end
        return string.format('%.17g', value)
    elseif t == 'string' then
        return '"' .. value:gsub('[%c"\\]', function(c)
            if c == '"' then return '\\"' end
            if c == '\\' then return '\\\\' end
            return string.format('\\u%04x', c:byte())
        end) .. '"'
    elseif t == 'table' then
        if #value > 0 or next(value) == nil then
            local items = {}
            for i, item in ipairs(value) do
                items[i] = encode(item)
            end
            return '[' .. table.concat(items, ',') .. ']'
        end
        local keys = {}
        for key in pairs(value) do
            table.insert(keys, tostring(key))
        end
        table.sort(keys)
        local items = {}
        for _, key in ipairs(keys) do
            table.insert(items, encode(key) .. ':' .. encode(value[key]))
        end
        return '{' .. table.concat(items, ',') .. '}'
    end
    return encode(tostring(value))
end

local function emit(kind, payload)
    print('BENCH|' .. kind .. '|' .. payload)
end

return {
    encode = encode,
    -- A record with a JSON payload.
    record = function(kind, data)
        emit(kind, encode(data))
    end,
    -- Frame times in milliseconds, in chunks that keep log lines short.
    frames = function(name, run, frameTimes)
        local chunkSize = 400
        local chunks = math.max(1, math.ceil(#frameTimes / chunkSize))
        for chunk = 1, chunks do
            local values = {}
            for i = (chunk - 1) * chunkSize + 1, math.min(chunk * chunkSize, #frameTimes) do
                table.insert(values, string.format('%.3f', frameTimes[i]))
            end
            emit('frames', string.format('%s|%d|%d|%d|%s', name, run, chunk, chunks, table.concat(values, ',')))
        end
    end,
}
