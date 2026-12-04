-- Run settings. scripts/benchmark/openmw-benchmark.py replaces this file in its copy of the mod; these defaults apply
-- when the mod is installed by hand.
return {
    -- Names from scenarios.lua to run, in this order; nil runs all of them.
    scenarios = nil,
    -- Number of times each scenario is measured.
    repeats = 1,
    -- Seconds the camera holds its first pose before measuring, so that the scene finishes loading.
    warmup = 6,
    -- Seconds measured per run. The camera path takes exactly this long.
    duration = 20,
    -- Seconds to wait after the game starts before the first scenario.
    startDelay = 3,
    -- Quit the game when all scenarios are done.
    quit = true,
}
