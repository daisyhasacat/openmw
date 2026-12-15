# Benchmarks

`scripts/benchmark` measures frame times on fixed camera paths through the vanilla game, and compares builds. The same
scenarios run on this fork's Metal build and on vanilla upstream OpenMW with OpenSceneGraph, because the measuring is
done by a Lua mod that uses only Lua API that upstream also has.

- `scripts/benchmark/mod` is the Lua mod. Its global script stages each scenario: weather, time of day, the player's
  position and any spawned creatures. Its player script hides the HUD, moves the camera along the scenario's path and
  times every frame with `core.getRealTime()`. It writes `BENCH|...` lines to `openmw.log` and quits the game at the end.
- `scripts/benchmark/openmw-benchmark.py` runs one build on a temporary profile, reads the results from the log and
  writes them to a JSON file. It also compares results files.

## Running

Each run needs the vanilla `Data Files` folder with `Morrowind.esm`, `Tribunal.esm`, `Bloodmoon.esm` and their BSA
archives. Pass it with `--data` or set `OPENMW_BENCHMARK_DATA`.

```sh
export OPENMW_BENCHMARK_DATA="/path/to/Morrowind/Data Files"
scripts/benchmark/openmw-benchmark.py run --openmw build-metal/OpenMW.app --label metal
scripts/benchmark/openmw-benchmark.py run --openmw /path/to/upstream/build/OpenMW.app --label osg
scripts/benchmark/openmw-benchmark.py compare benchmark-results/osg.json benchmark-results/metal.json
```

`compare` treats the first file as the baseline and shows the change for the others. `--metric` picks the column:
`fps` (the default), `low1_fps`, `median_ms`, `p95_ms`, `p99_ms`, `max_ms`, `stutters` or `warmup_max_ms`.

Useful options for `run`:

- `--scenario NAME`, repeatable, runs only these scenarios. `scripts/benchmark/openmw-benchmark.py list` lists them.
- `--repeats N` (default 3) measures each scenario N times; the summary is the median over the runs, and
  `fps_spread_pct` in the JSON shows how much the runs differed.
- `--warmup S` (default 6) and `--duration S` (default 20) set the seconds before and during the measurement of each
  run. The camera path always takes exactly the measured duration, so a faster build draws more frames of the same
  path.
- `--setting 'Section:key=value'`, repeatable, adds a setting, for example `--setting 'Shadows:enable shadows=true'`.
- `--keep-profile` keeps the temporary profile with its `openmw.log`.
- `--console DIR` enables the external console (`scripts/openmw-console.py`) during the run.
- `--osg-stats FILE` also sets `OPENMW_OSG_STATS_FILE`. On upstream this records per-frame engine and GPU timings;
  the Metal build only writes resource counts there.

A full run of all scenarios with three repeats takes about 17 minutes.

## Profiles

- `--profile vanilla` (the default) uses only the vanilla `Data Files` folder from `--data`.
- `--profile modded` uses the data folders, content files, fallback values and `settings.cfg` from your OpenMW
  configuration folder (`--user-config`, by default the platform's usual one), and reads mods saved in your
  `data-local` folder (`--data-local`). They are copied into the temporary profile; the originals are not changed.

Scenarios that need content the profile does not load, such as the Tamriel Rebuilt ones, are skipped and listed as
skipped.

## Profile and settings

The profile follows the isolated vanilla test profile in `AGENTS.md`: a temporary `--config` and `--user-data`, only
the vanilla data folder plus the benchmark mod, and the three vanilla content files. A SaveSpace build gets an empty SaveSpace folder in the profile, so it does not sync with your account. The game starts a new game in
Balmora with `--skip-menu --no-sound`, which skips character creation.

Both builds get the same `settings.cfg`: vsync off, no frame rate limit, borderless fullscreen at the desktop
resolution, and a viewing distance of 163840 units (20 cells, `--view-distance`) with distant terrain and object
paging. Everything else is the default, which is the same in both builds, or with the modded profile your own
settings. On macOS, a windowed Metal app is held
to the display's refresh rate even with vsync off, because the window server composites its frames, while OpenGL is
not held back; `--windowed` with `--resolution` runs in a window anyway. Other windows or notifications over the game,
including macOS's Game Mode notification and screen captures, have the same effect while they are shown, so the first
scenario starts after `--start-delay` (default 15) seconds. Frames near the refresh interval, such as 8.3 ms at 120 Hz,
are a sign of this; the script warns about runs where more than 5% of the frames are stutters. Use several repeats,
whose median ignores a disturbed run, and keep other apps from showing notifications during a run.

Each result records the size the game rendered at (from `ui.screenSize()`), and `compare` notes when the files
differ in rendered size, settings or completeness.

## Scenarios

Scenarios are in `scripts/benchmark/mod/scripts/benchmark/scenarios.lua`. They are placed by cell name, so they need
no coordinates: an exterior scenario is centered on all exterior cells with the given names, on the terrain, and an
interior one on the center of the cell's lights. Time is stopped at the scenario's hour, and the weather is set before
the player arrives in the region, so it applies without a transition.

| Scenario | What it stresses |
| --- | --- |
| `balmora_orbit` | dense town with NPCs |
| `vivec_flyover` | the whole of Vivec and the water |
| `sadrith_mora_orbit` | large Telvanni models and the sea |
| `ghostgate_vista` | view distance over the Ashlands |
| `seyda_neen_street` | small town at head height |
| `aldruhn_ashstorm` | ash storm particles and fog |
| `pelagiad_night` | night lighting |
| `pelagiad_crowd` | sixty animated creatures |
| `mages_guild_interior` | interior with sixty lights |
| `high_fane_interior` | large interior |
| `mournhold_bazaar` | quasi-exterior with sky and NPCs |
| `old_ebonheart_orbit`, `_street`, `_flyover`, `_night` | Tamriel Rebuilt's Old Ebonheart; needs `TR_Mainland.esm` |

Camera paths are `orbit` (circles the anchor, looking at it), `pan` (turns in place) and `line` (flies between two
offsets). To add a scenario, add an entry to the table; the other fields are described at the top of the file.

## Results

The JSON file has, per scenario, the summary and every run with its statistics and raw frame times in milliseconds.
The statistics are:

- `fps`: frames divided by the measured time.
- `low1_fps`: the average frame rate of the slowest 1% of frames.
- `median_ms`, `p95_ms`, `p99_ms`, `max_ms`: frame time percentiles.
- `stutters`: frames longer than 2.5 times the run's median.
- `warmup_max_ms`: the longest frame before the measurement, which usually includes loading the scenario's cells.

The frame times are the time between frames as the game sees it, whichever of the CPU and the GPU limits it. The
numbers compare builds on the same machine and display; they are not comparable across machines.

## Building upstream to compare

Build upstream from a separate worktree, so that it does not share a build directory with the fork:

```sh
git fetch origin master
git worktree add --detach ../openmw-upstream origin/master
```

Configure it like `build-metal` in `AGENTS.md` (upstream uses OpenGL on macOS) with Qt added to `CMAKE_PREFIX_PATH`
and `-DBUILD_LAUNCHER=ON`, since upstream's macOS packaging needs Qt, and build only the `openmw` target.
