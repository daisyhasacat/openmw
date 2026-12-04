-- Benchmark scenarios for the vanilla Morrowind, Tribunal and Bloodmoon data.
--
-- place: where the scenario runs.
--   exterior: exterior cell names; the anchor is the center of all cells with these names, on the terrain or the
--     water. offset moves it by { x, y } game units.
--   interior: an interior or quasi-exterior cell name; the anchor is the center of the cell's lights.
-- requires: content files the scenario needs; it is skipped when one is not loaded.
-- weather: a weather record id, applied before the player arrives (exteriors and quasi-exteriors only).
-- hour: game hour; time is stopped while the benchmark runs.
-- spawn: creatures placed in a ring around the anchor for the scenario, then removed.
-- camera: the path, which takes exactly the measured duration, relative to the anchor.
--   orbit: circles the anchor at `radius` and `height`, looking at `lookHeight` above it.
--   pan: turns in place at `height`, looking `pitch` radians down.
--   line: moves from `from` to `to` (offsets from the anchor), looking along the path and `pitch` radians down.
-- The center of these cells is in the harbor; the offsets move to the densest part of the city.
local oldEbonheartCells = { 'Old Ebonheart', 'Old Ebonheart, Docks', 'Ebon Tower' }
local oldEbonheart = { exterior = oldEbonheartCells, offset = { 3000, -4000 } }
local oldEbonheartStreet = { exterior = oldEbonheartCells, offset = { 4608, -3584 } }

return {
    {
        name = 'balmora_orbit',
        description = 'Dense town with NPCs, orbiting above the streets',
        place = { exterior = { 'Balmora' } },
        weather = 'clear',
        hour = 13,
        camera = { kind = 'orbit', radius = 2200, height = 900, lookHeight = 100, turns = 1 },
    },
    {
        name = 'vivec_flyover',
        description = 'All of the Vivec cantons and the water, flying across the city',
        place = {
            exterior = {
                'Vivec',
                'Vivec, Foreign Quarter',
                'Vivec, Arena',
                'Vivec, Hlaalu',
                'Vivec, Redoran',
                'Vivec, St. Delyn',
                'Vivec, St. Olms',
                'Vivec, Telvanni',
                'Vivec, Temple',
            },
        },
        weather = 'clear',
        hour = 13,
        camera = { kind = 'line', from = { -9000, 9000, 2500 }, to = { 9000, -9000, 2500 }, pitch = 0.3 },
    },
    {
        name = 'sadrith_mora_orbit',
        description = 'Telvanni towers and the sea, orbiting wide',
        place = { exterior = { 'Sadrith Mora' } },
        weather = 'clear',
        hour = 13,
        camera = { kind = 'orbit', radius = 3500, height = 1600, lookHeight = 400, turns = 1 },
    },
    {
        name = 'ghostgate_vista',
        description = 'Long view distance over the Ashlands and Red Mountain, turning in place',
        place = { exterior = { 'Ghostgate' } },
        weather = 'clear',
        hour = 13,
        camera = { kind = 'pan', height = 2500, pitch = 0.08, turns = 1 },
    },
    {
        name = 'seyda_neen_street',
        description = 'Small town at head height, turning in place',
        place = { exterior = { 'Seyda Neen' } },
        weather = 'clear',
        hour = 13,
        camera = { kind = 'pan', height = 130, pitch = 0.0, turns = 1 },
    },
    {
        name = 'aldruhn_ashstorm',
        description = 'Ash storm particles and fog over Ald-ruhn',
        place = { exterior = { 'Ald-ruhn' } },
        weather = 'ashstorm',
        hour = 13,
        camera = { kind = 'orbit', radius = 1800, height = 600, lookHeight = 100, turns = 1 },
    },
    {
        name = 'pelagiad_night',
        description = 'Night with town lights, orbiting',
        place = { exterior = { 'Pelagiad' } },
        weather = 'clear',
        hour = 23,
        camera = { kind = 'orbit', radius = 1600, height = 500, lookHeight = 100, turns = 1 },
    },
    {
        name = 'pelagiad_crowd',
        description = 'Sixty animated creatures around the camera',
        place = { exterior = { 'Pelagiad' } },
        weather = 'clear',
        hour = 13,
        spawn = { records = { 'guar', 'netch_bull' }, count = 60, radius = 1200, distance = 2400 },
        camera = { kind = 'orbit', radius = 1400, height = 450, lookHeight = 50, turns = 1 },
    },
    {
        name = 'mages_guild_interior',
        description = 'Interior with sixty lights',
        place = { interior = 'Ald-ruhn, Guild of Mages' },
        hour = 13,
        camera = { kind = 'pan', height = 0, pitch = 0.15, turns = 1 },
    },
    {
        name = 'high_fane_interior',
        description = 'Large temple interior',
        place = { interior = 'Vivec, High Fane' },
        hour = 13,
        camera = { kind = 'pan', height = 100, pitch = 0.1, turns = 1 },
    },
    {
        name = 'mournhold_bazaar',
        description = 'Quasi-exterior market with sky and NPCs',
        place = { interior = 'Mournhold, Great Bazaar' },
        weather = 'clear',
        hour = 13,
        camera = { kind = 'pan', height = 300, pitch = 0.1, turns = 1 },
    },
    -- Tamriel Rebuilt
    {
        name = 'old_ebonheart_orbit',
        description = 'Old Ebonheart, the largest Tamriel Rebuilt city, orbiting wide',
        requires = { 'TR_Mainland.esm' },
        place = oldEbonheart,
        weather = 'clear',
        hour = 13,
        camera = { kind = 'orbit', radius = 3500, height = 1400, lookHeight = 200, turns = 1 },
    },
    {
        name = 'old_ebonheart_street',
        description = 'Old Ebonheart at head height, turning in place',
        requires = { 'TR_Mainland.esm' },
        place = oldEbonheartStreet,
        weather = 'clear',
        hour = 13,
        camera = { kind = 'pan', height = 130, pitch = 0.0, turns = 1 },
    },
    {
        name = 'old_ebonheart_flyover',
        description = 'Flying low across Old Ebonheart and its docks',
        requires = { 'TR_Mainland.esm' },
        place = oldEbonheart,
        weather = 'clear',
        hour = 13,
        camera = { kind = 'line', from = { -9000, -6000, 1200 }, to = { 9000, 6000, 1200 }, pitch = 0.2 },
    },
    {
        name = 'old_ebonheart_night',
        description = 'Old Ebonheart at night with its lights',
        requires = { 'TR_Mainland.esm' },
        place = oldEbonheart,
        weather = 'clear',
        hour = 23,
        camera = { kind = 'orbit', radius = 2500, height = 800, lookHeight = 100, turns = 1 },
    },
}
