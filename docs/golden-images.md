# Golden-image tests

`scripts/golden/openmw-golden.py` checks that the renderer still draws what it drew before. It stages fixed views of
the vanilla game and captures them as screenshots. It then compares them with reference images captured earlier on a
known-good build, and fails when a view changes.

Use it around renderer changes: capture references before the change, and check after it.

```sh
scripts/golden/openmw-golden.py list      # the views
scripts/golden/openmw-golden.py update    # capture references with the current build
# ... change the renderer, rebuild ...
scripts/golden/openmw-golden.py check     # capture again and compare; exits 1 when a view changed
```

A full run of all views takes about five minutes. `--view NAME` (repeatable) limits a run to some views, and
`--openmw PATH` runs another `OpenMW.app`, for example a build of the previous commit, to capture references from.

## How a view is captured

Each run starts the game with `scripts/openmw_agent` (`docs/agent-testing.md`): a vanilla profile with the three
vanilla content files, a 1280x720 window, and the settings at the top of `scripts/golden/views.json`. These include
distant terrain, shadows, shader water with refraction, and a five-cell view distance. Views that need other
settings run in a separate instance. The game starts with `--random-seed 1` in the empty test cell `ToddTest`, and
the runner pauses it through the external console. Pausing stops the simulation and the renderer's clock, so water,
clouds, particles and actors hold still.

For each view the runner:

1. sets the hour and, for weather, changes the weather of the view's region while the player is in another region,
   so that the weather applies on arrival without a transition;
2. teleports the player out of sight (under the terrain, or under an interior's floor) and puts a static camera at the
   view's position with the HUD hidden;
3. captures the scene without the GUI every second until three frames in a row are the same, so that cells, distant
   terrain and textures have finished loading.

## Views

`scripts/golden/views.json` lists the views. Each has a camera `position` and either `yaw` and `pitch` (radians; yaw 0
looks north, positive pitch looks down) or a `look_at` point, in game units. It may also have an interior `cell`, an
`hour`, a `weather` record id (`clear`, `cloudy`, `foggy`, `overcast`, `rain`, `thunderstorm`, `ashstorm`, `blight`,
`snow`, `blizzard`), extra `settings` (`Section:key=value`), and a `noise_percent`.

Use stable subjects: actors stay where their cell places them because the game is paused before they load, but
thunderstorms flash at random. Changing a view's definition marks its reference as stale; run `update --view NAME`
for it.

## Comparing

A pixel differs when one of its channels differs by more than `--tolerance` (default 8 of 255). A view matches when
no more than `--max-percent` of its pixels differ (default 0.15%), or no more than its `noise_percent`. Frames are
identical within a run, but not quite between runs: random state such as light flicker advances for a varying number
of frames before the game is paused, which changes a few hundred pixels. A missing or misdrawn object changes far
more, but a check passing does not prove that nothing changed: look at the `compare` images of views with
differences when a change should not affect them.

Some views have a `noise_percent` because parts of them keep changing while the game is paused: flickering lights,
and a spot in the Vivec water reflection. Others have animated textures, such as the ghost fence and rain ripples,
which are drawn as they are at the moment the game pauses. Those views settle once frames differ by no more than that share, and the
same share may differ from the reference. These allowances hide real changes in a few hundred pixels of those views;
remove them once paused frames are stable.

`check` writes its capture and report to `golden-images/runs/<time>/`, and `update` writes references to
`golden-images/references/`. Both folders are ignored by git: the images depend on the GPU, the resolution and the
game data, so each machine keeps its own. For each view that changed, the report folder has `<view>.diff.png`, with
differing pixels in red and smaller differences in blue, and `<view>.compare.png`, with the reference, the new
capture and the difference side by side at half size. `report.json` has the numbers. `compare REFERENCES RUN`
compares two existing capture folders again, for example with another tolerance.

A capture is only meaningful against references from the same machine and resolution, with the same `views.json`.
The report notes stale references and captures that did not settle.
