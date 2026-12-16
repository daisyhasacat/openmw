#!/usr/bin/env python3
"""Golden-image tests for the renderer: captures fixed views of the vanilla game and compares them with reference
images. See docs/golden-images.md.

  openmw-golden.py list
  openmw-golden.py update                 # capture references with the current build
  openmw-golden.py check                  # capture again and compare with the references
  openmw-golden.py compare REFERENCES RUN # compare two capture folders
"""

import argparse
import datetime
import hashlib
import json
import math
import re
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))

import imagediff  # noqa: E402
from openmw_agent import instance as instances  # noqa: E402

REPO = HERE.parents[1]
VIEWS = HERE / "views.json"
DEFAULT_ROOT = REPO / "golden-images"
CELL_SIZE = 8192
MANIFEST = "capture.json"
# Exterior cells used to change the weather: the forced weather change on arrival only happens when the player comes
# from another region (MWWorld::WeatherManager::playerTeleported).
STAGING_CELLS = [(0, 22), (17, 4)]
LUA_ERROR = re.compile(r'\[string ".*"\]:\d+: ')


class GoldenError(RuntimeError):
    pass


def load_views():
    data = json.loads(VIEWS.read_text())
    names = set()
    for view in data["views"]:
        if view["name"] in names:
            raise GoldenError(f"Duplicate view {view['name']}")
        names.add(view["name"])
    return data


def view_hash(view, base_settings):
    """Identifies what a view captures, so references from an older definition are reported as stale."""
    key = {k: v for k, v in view.items() if k not in ("description", "noise_percent")}
    key["base_settings"] = base_settings
    return hashlib.sha256(json.dumps(key, sort_keys=True).encode()).hexdigest()[:16]


def select_views(data, names):
    if not names:
        return data["views"]
    by_name = {view["name"]: view for view in data["views"]}
    unknown = [name for name in names if name not in by_name]
    if unknown:
        raise GoldenError(f"Unknown views: {', '.join(unknown)}. Run 'list' to see them.")
    return [by_name[name] for name in names]


def lua_string(text):
    return json.dumps(text)


def lua_vector(values):
    return "util.vector3({:.6f}, {:.6f}, {:.6f})".format(*values)


def camera_angles(camera):
    """Yaw and pitch of the view. Yaw 0 looks north (+Y), positive pitch looks down."""
    if "look_at" in camera:
        dx, dy, dz = (camera["look_at"][i] - camera["position"][i] for i in range(3))
        return math.atan2(dx, dy), -math.atan2(dz, math.hypot(dx, dy))
    return camera.get("yaw", 0.0), camera.get("pitch", 0.0)


def build_info(binary):
    commit = subprocess.run(
        ["git", "-C", str(REPO), "describe", "--always", "--dirty"], capture_output=True, text=True
    ).stdout.strip()
    stat = Path(binary).stat()
    return {
        "binary": str(binary),
        "binary_modified": datetime.datetime.fromtimestamp(stat.st_mtime).isoformat(timespec="seconds"),
        "commit": commit or None,
    }


class Runner:
    def __init__(self, args, data):
        self.args = args
        self.data = data

    def log(self, text):
        print(text, file=sys.stderr, flush=True)

    def lua(self, console, code, context="global", wait=0.5, until=None):
        output = console.run(
            "lua", "local util = require('openmw.util')\n" + code, context=context, wait=wait, until=until
        )
        # The console echoes the code; Lua errors are the lines that start with the chunk's name.
        errors = [line for line in output.splitlines() if LUA_ERROR.match(line)]
        if errors:
            raise GoldenError("Lua failed: " + " | ".join(errors))
        return output

    def stage(self, console, view):
        """Moves the player and the camera to the view, with its hour and weather, while the game is paused."""
        camera = view["camera"]
        position = camera["position"]
        hour = view.get("hour", 13)
        interior = view.get("cell")
        if interior:
            cell = f"world.getCellByName({lua_string(interior)})"
            # Below the floor, out of sight.
            player = lua_vector((position[0], position[1], position[2] - 3000))
        else:
            gx, gy = math.floor(position[0] / CELL_SIZE), math.floor(position[1] / CELL_SIZE)
            cell = f"world.getExteriorCell({gx}, {gy})"
            player = None

        prelude = f"""
local world = require('openmw.world')
local core = require('openmw.core')
local player = world.players[1]
local cell = {cell}
world.mwscript.getGlobalVariables(player).gamehour = {hour}
"""
        weather = view.get("weather")
        if weather:
            staging = ", ".join(f"{{ {x}, {y} }}" for x, y in STAGING_CELLS)
            self.lua(
                console,
                prelude
                + f"""
if not cell.region then error('cell has no region for weather') end
for _, grid in ipairs({{ {staging} }}) do
    local stagingCell = world.getExteriorCell(grid[1], grid[2])
    if stagingCell.region ~= cell.region then
        player:teleport(stagingCell, util.vector3((grid[1] + 0.5) * {CELL_SIZE}, (grid[2] + 0.5) * {CELL_SIZE}, 2000),
            {{ onGround = false }})
        break
    end
end
""",
            )
            time.sleep(1.0)
            self.lua(
                console,
                prelude
                + f"""
local record = core.weather.records[{lua_string(weather)}]
if not record then error('unknown weather ' .. {lua_string(weather)}) end
core.weather.changeWeather(cell.region, record)
""",
            )

        if player is None:
            # Exteriors: under the terrain, below the camera, so that the right cells load.
            player = (
                f"util.vector3({position[0]:.6f}, {position[1]:.6f}, "
                f"core.land.getHeightAt(util.vector3({position[0]:.6f}, {position[1]:.6f}, 0), cell) - 600)"
            )
        self.lua(console, prelude + f"player:teleport(cell, {player}, {{ onGround = false }})\n")
        time.sleep(0.5)

        yaw, pitch = camera_angles(camera)
        output = self.lua(
            console,
            f"""
local camera = require('openmw.camera')
local core = require('openmw.core')
local self = require('openmw.self')
camera.setStaticPosition({lua_vector(position)})
camera.setYaw({yaw:.6f})
camera.setPitch({pitch:.6f})
camera.setExtraYaw(0)
camera.setExtraPitch(0)
camera.setExtraRoll(0)
camera.setRoll(0)
local current = nil
if self.cell.isExterior or self.cell:hasTag('QuasiExterior') then
    local weather = core.weather.getCurrent(self.cell)
    current = weather and weather.recordId
end
print('GOLDEN|' .. self.cell.name .. '|' .. tostring(current))
""",
            context="player",
            # A slow frame, such as the first after a teleport, can delay the answer past the usual wait. The echoed
            # code contains the marker too, but not at the start of a line.
            until="\nGOLDEN|",
        )
        state = next((line for line in output.splitlines() if line.startswith("GOLDEN|")), None)
        if state is None:
            raise GoldenError("The camera was not set: " + output.strip()[-300:])
        _, cell_name, current_weather = state.split("|", 2)
        if weather and current_weather != weather:
            raise GoldenError(f"Weather is {current_weather}, expected {weather}")
        if interior and cell_name.lower() != interior.lower():
            raise GoldenError(f"Player is in {cell_name}, expected {interior}")
        return cell_name

    def settle(self, console, path, noise_percent):
        """Captures frames until the last three are the same, so that cells, terrain and textures have finished
        loading. With noise_percent, frames are the same when no more than that percentage of pixels differs by more
        than the tolerance. Returns (settled, seconds, frames)."""
        started = time.monotonic()
        time.sleep(self.args.min_wait)
        previous = None
        same = 0
        frames = 0
        while True:
            console.screenshot(path, gui=False)
            frames += 1
            if noise_percent:
                current = imagediff.read_png(path)
                matches = previous is not None and (
                    imagediff.compare(previous, current, self.args.tolerance).fraction * 100 <= noise_percent
                )
            else:
                current = hashlib.sha256(path.read_bytes()).digest()
                matches = current == previous
            same = same + 1 if matches else 0
            previous = current
            elapsed = time.monotonic() - started
            if same >= 2:
                return True, elapsed, frames
            if elapsed >= self.args.settle_timeout:
                return False, elapsed, frames
            time.sleep(self.args.interval)

    def capture(self, views, out):
        """Captures views into the folder out, with one game instance per set of settings. Returns the manifest."""
        out.mkdir(parents=True, exist_ok=True)
        binary = instances.find_binary(self.args.openmw)
        base = self.data["settings"]
        manifest_path = out / MANIFEST
        manifest = json.loads(manifest_path.read_text()) if manifest_path.is_file() else {}
        manifest.update(
            {
                "captured": datetime.datetime.now().isoformat(timespec="seconds"),
                "build": build_info(binary),
                "resolution": [self.args.width, self.args.height],
            }
        )
        results = manifest.setdefault("views", {})

        groups = {}
        for view in views:
            groups.setdefault(tuple(view.get("settings", [])), []).append(view)

        failed = []
        for extra, group in groups.items():
            settings = list(base) + list(extra)
            self.log(f"Starting OpenMW for {len(group)} view(s)" + (f" with {', '.join(extra)}" if extra else ""))
            inst = instances.start(
                name=self.args.instance,
                openmw=self.args.openmw,
                start_cell="ToddTest",
                width=self.args.width,
                height=self.args.height,
                settings=settings,
                data=self.args.data,
                # Light flicker and particles start from random values.
                arguments=["--random-seed", "1"],
            )
            try:
                console = inst.console
                # Pausing stops the simulation and the renderer's clock, so that water, particles, clouds and actors
                # hold still and every frame is identical.
                self.lua(console, "local world = require('openmw.world')\nworld.pause('golden')\nworld.setGameTimeScale(0)")
                self.lua(
                    console,
                    """
local camera = require('openmw.camera')
local I = require('openmw.interfaces')
camera.setMode(camera.MODE.Static, true)
camera.showCrosshair(false)
if I.UI then I.UI.setHudVisibility(false) end
""",
                    context="player",
                )
                for view in group:
                    name = view["name"]
                    path = out / f"{name}.png"
                    try:
                        cell = self.stage(console, view)
                        settled, seconds, frames = self.settle(console, path, view.get("noise_percent", 0))
                    except Exception as error:  # noqa: BLE001 - reported per view
                        self.log(f"  {name}: FAILED: {error}")
                        failed.append(name)
                        results.pop(name, None)
                        continue
                    results[name] = {
                        "hash": view_hash(view, base),
                        "cell": cell,
                        "settled": settled,
                        "seconds": round(seconds, 1),
                        "frames": frames,
                    }
                    note = "" if settled else " (did not settle; the image may still change)"
                    self.log(f"  {name}: {cell}, {seconds:.1f} s{note}")
                errors = inst.log_tail(20, pattern=r" E\]")
                if errors:
                    self.log("Errors in openmw.log:\n" + errors)
            finally:
                instances.stop(self.args.instance)
        manifest_path.write_text(json.dumps(manifest, indent=1, sort_keys=True) + "\n")
        if failed:
            raise GoldenError(f"Could not capture: {', '.join(failed)}")
        return manifest


def compare_folders(references, run, views, args, report_dir):
    """Compares the views' images in run with references. Writes diff images and report.json in report_dir and
    returns the number of failures."""
    report_dir.mkdir(parents=True, exist_ok=True)
    reference_manifest = json.loads((references / MANIFEST).read_text()) if (references / MANIFEST).is_file() else {}
    run_manifest = json.loads((run / MANIFEST).read_text()) if (run / MANIFEST).is_file() else {}
    base = load_views()["settings"]
    results = []
    failures = 0
    for view in views:
        name = view["name"]
        entry = {"name": name}
        reference_path, actual_path = references / f"{name}.png", run / f"{name}.png"
        reference_info = reference_manifest.get("views", {}).get(name, {})
        run_info = run_manifest.get("views", {}).get(name, {})
        if not reference_path.is_file():
            entry["status"] = "no reference"
        elif not actual_path.is_file():
            entry["status"] = "not captured"
        else:
            try:
                reference = imagediff.read_png(reference_path)
                actual = imagediff.read_png(actual_path)
                difference = imagediff.compare(reference, actual, args.tolerance)
            except imagediff.ImageError as error:
                entry.update(status="error", message=str(error))
            else:
                entry.update(
                    differing_pixels=difference.differing,
                    differing_percent=round(100 * difference.fraction, 4),
                    max_difference=difference.max_difference,
                    mean_difference=round(difference.mean_difference, 4),
                )
                if difference.mask is None:
                    entry["status"] = "identical"
                elif difference.fraction * 100 <= max(args.max_percent, view.get("noise_percent", 0)):
                    entry["status"] = "within tolerance"
                else:
                    entry["status"] = "different"
                if difference.mask is not None:
                    diff = imagediff.diff_image(reference, difference, args.tolerance)
                    imagediff.write_png(report_dir / f"{name}.diff.png", diff)
                    imagediff.write_png(
                        report_dir / f"{name}.compare.png", imagediff.side_by_side([reference, actual, diff])
                    )
                    entry["compare_image"] = str(report_dir / f"{name}.compare.png")
        expected = view_hash(view, base)
        if reference_info and reference_info.get("hash") != expected:
            entry["stale_reference"] = True
        if reference_info and not reference_info.get("settled", True) or run_info and not run_info.get("settled", True):
            entry["unsettled"] = True
        if entry["status"] not in ("identical", "within tolerance"):
            failures += 1
        results.append(entry)

    report = {
        "references": str(references),
        "run": str(run),
        "reference_build": reference_manifest.get("build"),
        "run_build": run_manifest.get("build"),
        "tolerance": args.tolerance,
        "max_percent": args.max_percent,
        "views": results,
    }
    (report_dir / "report.json").write_text(json.dumps(report, indent=1) + "\n")

    if reference_manifest.get("resolution") and run_manifest.get("resolution") and (
        reference_manifest["resolution"] != run_manifest["resolution"]
    ):
        print(f"Note: resolutions differ ({reference_manifest['resolution']} and {run_manifest['resolution']})")
    width = max(len(entry["name"]) for entry in results)
    for entry in results:
        line = f"{entry['name']:<{width}}  {entry['status']}"
        if "differing_percent" in entry and entry["status"] != "identical":
            line += (
                f": {entry['differing_percent']}% of pixels over {args.tolerance}, "
                f"max {entry['max_difference']}, mean {entry['mean_difference']}"
            )
        if entry.get("message"):
            line += f": {entry['message']}"
        if entry.get("stale_reference"):
            line += " [reference is from an older view definition; run update]"
        if entry.get("unsettled"):
            line += " [a capture did not settle]"
        print(line)
        if entry.get("compare_image") and entry["status"] != "identical":
            print(f"{'':<{width}}  reference | actual | difference: {entry['compare_image']}")
    print(f"{len(results) - failures} of {len(results)} views match. Report: {report_dir / 'report.json'}")
    return failures


def command_list(args):
    data = load_views()
    width = max(len(view["name"]) for view in data["views"])
    for view in data["views"]:
        extra = f" [{', '.join(view['settings'])}]" if view.get("settings") else ""
        print(f"{view['name']:<{width}}  {view['description']}{extra}")


def command_update(args):
    data = load_views()
    views = select_views(data, args.view)
    references = Path(args.references)
    Runner(args, data).capture(views, references)
    print(f"Updated {len(views)} reference(s) in {references}")


def command_capture(args):
    data = load_views()
    views = select_views(data, args.view)
    Runner(args, data).capture(views, Path(args.out))
    print(f"Captured {len(views)} view(s) in {args.out}")


def command_check(args):
    data = load_views()
    views = select_views(data, args.view)
    references = Path(args.references)
    if not (references / MANIFEST).is_file():
        raise GoldenError(f"No references in {references}; capture them with 'update' on a known-good build first")
    run = Path(args.out) if args.out else DEFAULT_ROOT / "runs" / datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    try:
        Runner(args, data).capture(views, run)
    except GoldenError as error:
        print(f"Warning: {error}", file=sys.stderr)
    return 1 if compare_folders(references, run, views, args, run) else 0


def command_compare(args):
    data = load_views()
    views = select_views(data, args.view)
    report = Path(args.report) if args.report else Path(args.run)
    return 1 if compare_folders(Path(args.references_dir), Path(args.run), views, args, report) else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)

    def capture_options(command):
        command.add_argument("--view", action="append", default=[], help="only this view (repeatable)")
        command.add_argument("--openmw", help="OpenMW.app or binary to run (default: build-metal)")
        command.add_argument("--data", help="vanilla 'Data Files' folder (default: as for openmw-agent.py)")
        command.add_argument("--width", type=int, default=1280)
        command.add_argument("--height", type=int, default=720)
        command.add_argument("--instance", default="golden", help="name of the agent instance to use")
        command.add_argument("--min-wait", type=float, default=2.0, help="seconds before the first frame")
        command.add_argument("--interval", type=float, default=1.0, help="seconds between frames while settling")
        command.add_argument("--settle-timeout", type=float, default=60.0)
        command.add_argument(
            "--tolerance", type=int, default=8, help="channel difference (0-255) a pixel may have and still match"
        )

    def compare_options(command, tolerance=True):
        if tolerance:
            command.add_argument(
                "--tolerance", type=int, default=8, help="channel difference (0-255) a pixel may have and still match"
            )
        command.add_argument(
            "--max-percent", type=float, default=0.15, help="percentage of pixels allowed over the tolerance (default 0.15)"
        )

    references = str(DEFAULT_ROOT / "references")
    commands.add_parser("list", help="list the views")

    update = commands.add_parser("update", help="capture reference images")
    capture_options(update)
    update.add_argument("--references", default=references)

    capture = commands.add_parser("capture", help="capture images into a folder without comparing")
    capture_options(capture)
    capture.add_argument("--out", required=True)

    check = commands.add_parser("check", help="capture and compare with the references")
    capture_options(check)
    compare_options(check, tolerance=False)
    check.add_argument("--references", default=references)
    check.add_argument("--out", help="folder for the capture and report (default: golden-images/runs/<time>)")

    compare = commands.add_parser("compare", help="compare two capture folders")
    compare.add_argument("references_dir")
    compare.add_argument("run")
    compare.add_argument("--view", action="append", default=[])
    compare.add_argument("--report", help="folder for diff images and report.json (default: the run folder)")
    compare_options(compare)

    args = parser.parse_args()
    try:
        result = {
            "list": command_list,
            "update": command_update,
            "capture": command_capture,
            "check": command_check,
            "compare": command_compare,
        }[args.command](args)
    except (GoldenError, instances.InstanceError, imagediff.ImageError) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 2
    return result or 0


if __name__ == "__main__":
    sys.exit(main())
