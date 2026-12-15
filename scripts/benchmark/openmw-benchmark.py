#!/usr/bin/env python3
"""Runs the OpenMW benchmark scenarios on any OpenMW build and compares the results.

The measuring is done by the Lua mod in scripts/benchmark/mod, which uses only Lua API that upstream OpenMW also has,
so the same scenarios run on the Metal build and on vanilla upstream with OpenSceneGraph. This script runs one build
on a temporary profile with only the vanilla game data and fixed video settings, then reads the results from the log.

    openmw-benchmark.py run --openmw build-metal/OpenMW.app --data ".../Morrowind/Data Files" --label metal
    openmw-benchmark.py run --openmw ../openmw-upstream/build-osg/OpenMW.app --data ... --label osg
    openmw-benchmark.py compare benchmark-results/metal.json benchmark-results/osg.json
"""

import argparse
import datetime
import json
import math
import os
import platform
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
MOD_DIR = SCRIPT_DIR / "mod"
SCENARIOS_FILE = MOD_DIR / "scripts" / "benchmark" / "scenarios.lua"
CONTENT_FILES = ["Morrowind.esm", "Tribunal.esm", "Bloodmoon.esm"]
ARCHIVES = ["Morrowind.bsa", "Tribunal.bsa", "Bloodmoon.bsa"]
# A frame this much longer than the run's median counts as a stutter.
STUTTER_FACTOR = 2.5
# A run with more stutters than this fraction of its frames is reported. On macOS, a notification or another window
# over the game holds it to the display's refresh rate while it is shown.
DISTURBED_FRACTION = 0.05


def scenario_names():
    return re.findall(r"^\s*name = '([^']+)',", SCENARIOS_FILE.read_text(), re.MULTILINE)


def find_binary(path):
    path = Path(path).expanduser().resolve()
    if path.suffix == ".app":
        path = path / "Contents" / "MacOS" / "openmw"
    if not path.is_file():
        raise SystemExit(f"Not an OpenMW binary: {path}")
    return path


def lua_string(value):
    return "'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"


def write_config(path, args):
    scenarios = "nil"
    if args.scenario:
        scenarios = "{ " + ", ".join(lua_string(name) for name in args.scenario) + " }"
    path.write_text(
        "return {\n"
        f"    scenarios = {scenarios},\n"
        f"    repeats = {args.repeats},\n"
        f"    warmup = {args.warmup},\n"
        f"    duration = {args.duration},\n"
        f"    startDelay = {args.start_delay},\n"
        "    quit = true,\n"
        "}\n"
    )


def cfg_path(path):
    return '"' + str(path).replace("&", "&&").replace('"', '&"') + '"'


# Keys copied from the user's openmw.cfg for the modded profile, in their order. Options such as skip-menu, start or
# config includes are left out, and data-local is replaced with a temporary folder.
MODDED_KEYS = {"data", "content", "fallback", "fallback-archive", "groundcover", "encoding"}


def default_user_config():
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Preferences" / "openmw"
    if sys.platform == "win32":
        return Path(os.environ.get("USERPROFILE", Path.home())) / "Documents" / "My Games" / "OpenMW"
    return Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "openmw"


def default_data_local():
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "openmw" / "data"
    if sys.platform == "win32":
        return default_user_config() / "data"
    return Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local" / "share")) / "openmw" / "data"


def modded_cfg_lines(user_config):
    lines = []
    for line in (user_config / "openmw.cfg").read_text(errors="replace").splitlines():
        key = line.split("=", 1)[0].strip()
        if "=" in line and not line.lstrip().startswith("#") and key in MODDED_KEYS:
            lines.append(line.strip())
    if not any(line.startswith("content=") for line in lines):
        raise SystemExit(f"No content files in {user_config / 'openmw.cfg'}")
    return lines


def merge_settings(base, overrides):
    """Sets the overrides in settings.cfg text, keeping everything else in it."""
    pending = {section: dict(values) for section, values in overrides.items()}
    output = []
    section = None

    def flush(current):
        for key, value in pending.pop(current, {}).items():
            output.append(f"{key} = {value}")

    for line in base.splitlines():
        header = re.fullmatch(r"\s*\[(.+)\]\s*", line)
        if header:
            flush(section)
            section = header.group(1)
            output.append(line)
            continue
        match = re.fullmatch(r"\s*([^#=][^=]*?)\s*=.*", line)
        if match and section in pending and match.group(1) in pending[section]:
            key = match.group(1)
            output.append(f"{key} = {pending[section].pop(key)}")
            continue
        output.append(line)
    flush(section)
    for name in list(pending):
        if pending[name]:
            output += ["", f"[{name}]"]
            flush(name)
    return "\n".join(output) + "\n"


def write_profile(profile, data_dir, args):
    config_dir = profile / "config"
    mod_dir = profile / "mod"
    data_local = profile / "data-local"
    for directory in (config_dir, profile / "user-data", data_local):
        directory.mkdir(parents=True)
    shutil.copytree(MOD_DIR, mod_dir)
    write_config(mod_dir / "scripts" / "benchmark" / "config.lua", args)

    lines = [
        "replace=config",
        "replace=content",
        "replace=fallback-archive",
        "replace=groundcover",
        # The app bundle's openmw.cfg points data-local at the user's real data folder. The modded profile reads the
        # mods saved there, the vanilla profile gets an empty folder.
        "replace=data-local",
        f"data-local={cfg_path(args.data_local if args.profile == 'modded' else data_local)}",
    ]
    if args.profile == "modded":
        lines += modded_cfg_lines(args.user_config)
    else:
        lines.append(f"data={cfg_path(data_dir)}")
        lines += [f"fallback-archive={name}" for name in ARCHIVES]
        lines += [f"content={name}" for name in CONTENT_FILES]
    lines.append(f"data={cfg_path(mod_dir)}")
    lines.append("content=benchmark.omwscripts")
    (config_dir / "openmw.cfg").write_text("\n".join(lines) + "\n")

    width, height = args.resolution
    settings = {
        "Video": {
            "resolution x": width,
            "resolution y": height,
            # Borderless fullscreen at the desktop resolution by default. In a window, macOS composites the frames and
            # holds Metal to the display's refresh rate even without vsync, while OpenGL is not held back.
            "window mode": 2 if args.windowed else 1,
            "vsync mode": 0,
            "framerate limit": 0,
        },
        "Camera": {"viewing distance": args.view_distance},
        # Distant terrain and object paging draw what lies beyond the active cells.
        "Terrain": {"distant terrain": "true", "object paging": "true"},
    }
    for override in args.setting:
        match = re.fullmatch(r"([^:]+):([^=]+)=(.*)", override)
        if not match:
            raise SystemExit(f"Expected Section:key=value, got {override!r}")
        section, key, value = (part.strip() for part in match.groups())
        settings.setdefault(section, {})[key] = value

    base = ""
    if args.profile == "modded":
        user_settings = args.user_config / "settings.cfg"
        if user_settings.is_file():
            base = user_settings.read_text(errors="replace")
    (config_dir / "settings.cfg").write_text(merge_settings(base, settings))
    return settings


def parse_log(text):
    records = {"meta": None, "scenarios": [], "results": [], "errors": [], "skipped": [], "done": None}
    frames = {}
    log_info = {"version": None, "renderer": [], "data_directories": [], "content_files": []}
    for line in text.splitlines():
        if "Adding data directory" in line:
            log_info["data_directories"].append(line.split("Adding data directory", 1)[1].strip())
        elif "Loading content file" in line:
            log_info["content_files"].append(line.split("Loading content file", 1)[1].strip())
        elif log_info["version"] is None and re.search(r"OpenMW version", line):
            log_info["version"] = line.split("] ", 1)[-1].strip()
        elif re.search(r"Metal device:|OpenGL (renderer|vendor|version)|GL_RENDERER|Renderer:", line):
            log_info["renderer"].append(line.split("] ", 1)[-1].strip())

        index = line.find("BENCH|")
        if index < 0:
            continue
        kind, _, payload = line[index + len("BENCH|"):].partition("|")
        if kind == "frames":
            name, run, chunk, chunks, values = payload.split("|", 4)
            key = (name, int(run))
            frames.setdefault(key, {})[int(chunk)] = [float(v) for v in values.split(",") if v]
            frames[key]["count"] = int(chunks)
            continue
        try:
            data = json.loads(payload)
        except json.JSONDecodeError:
            records["errors"].append({"message": f"Unreadable record: {line.strip()}"})
            continue
        if kind == "meta":
            records["meta"] = data
        elif kind == "scenario":
            records["scenarios"].append(data)
        elif kind == "result":
            records["results"].append(data)
        elif kind == "error":
            records["errors"].append(data)
        elif kind == "skipped":
            records["skipped"].append(data)
        elif kind == "done":
            records["done"] = data

    assembled = {}
    for key, chunks in frames.items():
        count = chunks.pop("count")
        if sorted(chunks) != list(range(1, count + 1)):
            records["errors"].append({"message": f"Missing frame chunks for {key[0]} run {key[1]}"})
        assembled[key] = [value for chunk in sorted(chunks) for value in chunks[chunk]]
    return records, assembled, log_info


def percentile(sorted_values, q):
    if not sorted_values:
        return None
    position = (len(sorted_values) - 1) * q
    low = math.floor(position)
    high = math.ceil(position)
    return sorted_values[low] + (sorted_values[high] - sorted_values[low]) * (position - low)


def frame_stats(frames):
    if not frames:
        return None
    ordered = sorted(frames)
    total = sum(frames)
    median = percentile(ordered, 0.5)
    worst = ordered[-max(1, len(ordered) // 100):]
    return {
        "frames": len(frames),
        "seconds": total / 1000,
        "fps": len(frames) / (total / 1000),
        "mean_ms": total / len(frames),
        "median_ms": median,
        "p95_ms": percentile(ordered, 0.95),
        "p99_ms": percentile(ordered, 0.99),
        "max_ms": ordered[-1],
        "stdev_ms": statistics.pstdev(frames),
        # Average frame rate of the slowest 1% of frames.
        "low1_fps": 1000 / (sum(worst) / len(worst)),
        "stutters": sum(1 for value in frames if value > median * STUTTER_FACTOR),
    }


def summarize(runs):
    """Median over the runs of a scenario, so that one disturbed run does not move the result."""
    stats = [run["stats"] for run in runs if run.get("stats")]
    if not stats:
        return None
    keys = ["fps", "mean_ms", "median_ms", "p95_ms", "p99_ms", "max_ms", "low1_fps", "stutters", "warmup_max_ms"]
    summary = {"runs": len(stats)}
    for key in keys:
        values = [s[key] for s in stats if s.get(key) is not None]
        if values:
            summary[key] = statistics.median(values)
    if len(stats) > 1:
        fps = [s["fps"] for s in stats]
        summary["fps_spread_pct"] = (max(fps) - min(fps)) / statistics.median(fps) * 100
    return summary


def build_results(args, binary, settings, records, frames, log_info, profile, exit_info):
    scenario_info = {(s["name"], s["run"]): s for s in records["scenarios"]}
    lua_results = {(r["name"], r["run"]): r for r in records["results"]}
    scenarios = {}
    for key in sorted(set(scenario_info) | set(lua_results) | set(frames), key=lambda k: (k[0], k[1])):
        name, run = key
        stats = frame_stats(frames.get(key, []))
        result = lua_results.get(key, {})
        if stats is not None:
            stats["warmup_max_ms"] = result.get("warmupMaxMs")
        entry = scenarios.setdefault(name, {"runs": []})
        info = scenario_info.get(key, {})
        entry.setdefault("description", info.get("description"))
        entry["runs"].append(
            {
                "run": run,
                "stats": stats,
                "cell": result.get("cell", info.get("cell")),
                "weather": result.get("weather"),
                "screen": result.get("screen"),
                "ui_mode": result.get("uiMode"),
                "anchor": info.get("anchor"),
                "spawned": info.get("spawned"),
                "frames_ms": frames.get(key, []),
            }
        )
    order = {name: i for i, name in enumerate(scenario_names())}
    scenarios = dict(sorted(scenarios.items(), key=lambda item: order.get(item[0], len(order))))
    for entry in scenarios.values():
        entry["summary"] = summarize(entry["runs"])

    return {
        "label": args.label,
        "binary": str(binary),
        "started": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "complete": records["done"] is not None,
        "machine": {
            "platform": platform.platform(),
            "processor": platform.processor(),
            "chip": machine_chip(),
        },
        "settings": settings,
        "profile": args.profile,
        "user_config": str(args.user_config) if args.profile == "modded" else None,
        "config": {
            "repeats": args.repeats,
            "warmup": args.warmup,
            "duration": args.duration,
            "scenarios": args.scenario or None,
        },
        "engine": log_info,
        "lua": records["meta"],
        "errors": records["errors"],
        "skipped": records["skipped"],
        "exit": exit_info,
        "profile": str(profile) if args.keep_profile else None,
        "scenarios": scenarios,
    }


def machine_chip():
    if sys.platform == "darwin":
        try:
            return subprocess.run(
                ["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True, check=True
            ).stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            return None
    return None


def run_benchmark(args):
    binary = find_binary(args.openmw)
    data_dir = None
    if args.profile == "modded":
        args.user_config = Path(args.user_config).expanduser().resolve()
        args.data_local = Path(args.data_local).expanduser().resolve()
        if not (args.user_config / "openmw.cfg").is_file():
            raise SystemExit(f"No openmw.cfg in {args.user_config}")
    else:
        if not args.data:
            raise SystemExit("--data or OPENMW_BENCHMARK_DATA is required for the vanilla profile")
        data_dir = Path(args.data).expanduser().resolve()
        missing = [name for name in CONTENT_FILES + ARCHIVES if not (data_dir / name).is_file()]
        if missing:
            raise SystemExit(f"{data_dir} is missing {', '.join(missing)}")
    unknown = [name for name in args.scenario if name not in scenario_names()]
    if unknown:
        raise SystemExit(f"Unknown scenarios: {', '.join(unknown)}. Run 'list' to see them.")

    count = len(args.scenario) if args.scenario else len(scenario_names())
    timeout = args.timeout or 180 + count * args.repeats * (args.warmup + args.duration + 30)

    profile = Path(tempfile.mkdtemp(prefix="openmw-benchmark-"))
    log_path = profile / "config" / "openmw.log"
    try:
        settings = write_profile(profile, data_dir, args)
        env = dict(os.environ)
        env.pop("OPENMW_CONSOLE_DIR", None)
        # Keep a SaveSpace build from syncing the benchmark's saves with the user's account.
        env["SAVESPACE_HOME"] = str(profile / "savespace")
        if args.console:
            Path(args.console).mkdir(parents=True, exist_ok=True)
            env["OPENMW_CONSOLE_DIR"] = str(Path(args.console).resolve())
        if args.osg_stats:
            env["OPENMW_OSG_STATS_FILE"] = str(Path(args.osg_stats).expanduser().resolve())
        command = [
            str(binary),
            "--config", str(profile / "config"),
            "--user-data", str(profile / "user-data"),
            # Without --new-game, a skipped menu starts a new game without character creation.
            "--skip-menu",
            "--start", args.start_cell,
            "--no-sound",
        ]
        print(f"Running {count} scenario(s) x {args.repeats} on {binary}", file=sys.stderr)
        print(f"Profile: {profile}", file=sys.stderr)
        started = time.monotonic()
        with open(profile / "stdout.log", "wb") as stdout:
            process = subprocess.Popen(command, stdout=stdout, stderr=subprocess.STDOUT, env=env)
        exit_info = {"code": None, "timed_out": False}
        reported = 0
        while True:
            code = process.poll()
            text = log_path.read_text(errors="replace") if log_path.exists() else ""
            lines = [line for line in text.splitlines() if "BENCH|result|" in line]
            for line in lines[reported:]:
                data = json.loads(line.split("BENCH|result|", 1)[1])
                print(
                    f"  {data['name']} run {data['run']}: {data['fps']:.1f} fps, p95 {data['p95Ms']:.2f} ms",
                    file=sys.stderr,
                )
            reported = len(lines)
            if code is not None:
                exit_info["code"] = code
                break
            if time.monotonic() - started > timeout:
                exit_info["timed_out"] = True
                print(f"Timed out after {timeout} s; stopping the game", file=sys.stderr)
                stop(process)
                exit_info["code"] = process.returncode
                break
            if "BENCH|done|" in text:
                # The Lua script quits the game; give it time before stopping it.
                try:
                    exit_info["code"] = process.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    stop(process)
                    exit_info["code"] = process.returncode
                break
            time.sleep(1)

        text = log_path.read_text(errors="replace") if log_path.exists() else ""
        records, frames, log_info = parse_log(text)
        results = build_results(args, binary, settings, records, frames, log_info, profile, exit_info)
        if args.keep_profile:
            print(f"Kept profile: {profile}", file=sys.stderr)
    finally:
        if not args.keep_profile:
            shutil.rmtree(profile, ignore_errors=True)

    out = Path(args.out) if args.out else Path("benchmark-results") / f"{args.label}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(results, indent=1) + "\n")
    print_results(results)
    print(f"\nWrote {out}", file=sys.stderr)
    for name, entry in results["scenarios"].items():
        for run in entry["runs"]:
            stats = run.get("stats")
            if stats and stats["stutters"] > stats["frames"] * DISTURBED_FRACTION:
                print(
                    f"Warning: {name} run {run['run']} has {stats['stutters']} long frames "
                    f"({stats['stutters'] / stats['frames']:.0%}); something may have drawn over the game. "
                    "With several repeats the summary uses the median.",
                    file=sys.stderr,
                )
        modes = {run.get("ui_mode") for run in entry["runs"]} - {None}
        if modes:
            print(f"Warning: {name} measured with a menu open: {', '.join(sorted(modes))}", file=sys.stderr)
    for skipped in results["skipped"]:
        print(f"Skipped {skipped['name']}: needs {', '.join(skipped['missing'])}", file=sys.stderr)
    for error in results["errors"]:
        print(f"Error: {error.get('message')}", file=sys.stderr)
    if not results["complete"]:
        print("The benchmark did not finish; the results are partial.", file=sys.stderr)
        return 1
    return 1 if results["errors"] else 0


def stop(process):
    process.send_signal(signal.SIGTERM)
    try:
        process.wait(timeout=15)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def fmt(value, digits=1):
    return "-" if value is None else f"{value:.{digits}f}"


def print_results(results):
    print(f"\n{results['label']}: {results['binary']}")
    for line in results["engine"].get("renderer", [])[:2]:
        print(f"  {line}")
    screens = {tuple(run["screen"]) for entry in results["scenarios"].values() for run in entry["runs"] if run.get("screen")}
    for screen in sorted(screens):
        print(f"  Rendered at {screen[0]:.0f}x{screen[1]:.0f}")
    header = f"{'scenario':<24} {'runs':>4} {'fps':>8} {'1% low':>8} {'median':>8} {'p95':>8} {'p99':>8} {'stutter':>7}"
    print(header)
    print("-" * len(header))
    for name, entry in results["scenarios"].items():
        s = entry.get("summary") or {}
        print(
            f"{name:<24} {s.get('runs', 0):>4} {fmt(s.get('fps')):>8} {fmt(s.get('low1_fps')):>8} "
            f"{fmt(s.get('median_ms'), 2):>8} {fmt(s.get('p95_ms'), 2):>8} {fmt(s.get('p99_ms'), 2):>8} "
            f"{fmt(s.get('stutters'), 0):>7}"
        )
    print("Frame times in ms; with several runs, each value is the median over the runs.")


def compare(args):
    files = [json.loads(Path(path).read_text()) for path in args.results]
    base = files[0]
    labels = [f["label"] for f in files]
    names = list(base["scenarios"])
    for other in files[1:]:
        names += [name for name in other["scenarios"] if name not in names]

    metric = args.metric
    higher_is_better = metric in ("fps", "low1_fps")
    print(f"{metric} ({'higher' if higher_is_better else 'lower'} is better); change is relative to {labels[0]}")
    widths = [max(10, len(label) + 2) for label in labels]
    header = f"{'scenario':<24}" + "".join(f"{label:>{w}}" for label, w in zip(labels, widths))
    header += "".join(f"{'vs ' + label:>{max(12, len(label) + 5)}}" for label in labels[1:])
    print(header)
    print("-" * len(header))
    for name in names:
        values = [((f["scenarios"].get(name) or {}).get("summary") or {}).get(metric) for f in files]
        digits = 1 if metric in ("fps", "low1_fps", "stutters") else 2
        row = f"{name:<24}" + "".join(f"{fmt(v, digits):>{w}}" for v, w in zip(values, widths))
        for label, value in zip(labels[1:], values[1:]):
            width = max(12, len(label) + 5)
            if values[0] and value is not None:
                change = (value - values[0]) / values[0] * 100
                row += f"{change:>+{width - 1}.1f}%"
            else:
                row += f"{'-':>{width}}"
        print(row)
    def screens(f):
        return sorted(
            {tuple(run["screen"]) for entry in f["scenarios"].values() for run in entry["runs"] if run.get("screen")}
        )

    for f in files:
        if screens(f) != screens(files[0]):
            print(f"Note: {f['label']} rendered at {screens(f)}, {labels[0]} at {screens(files[0])}.")
        if not f.get("complete"):
            print(f"Note: {f['label']} did not finish all scenarios.")
        settings = {k: v for k, v in f.get("settings", {}).items()}
        if settings != files[0].get("settings"):
            print(f"Note: {f['label']} ran with different settings from {labels[0]}.")
    return 0


def parse_resolution(text):
    match = re.fullmatch(r"(\d+)x(\d+)", text)
    if not match:
        raise argparse.ArgumentTypeError("expected WIDTHxHEIGHT")
    return int(match.group(1)), int(match.group(2))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)

    run = commands.add_parser("run", help="run the scenarios on one build")
    run.add_argument("--openmw", required=True, help="OpenMW.app or the openmw binary")
    run.add_argument(
        "--data",
        default=os.environ.get("OPENMW_BENCHMARK_DATA"),
        help="the vanilla 'Data Files' folder for the vanilla profile (default: $OPENMW_BENCHMARK_DATA)",
    )
    run.add_argument(
        "--profile",
        choices=["vanilla", "modded"],
        default="vanilla",
        help="vanilla: Morrowind, Tribunal and Bloodmoon only. modded: the data folders, content files and "
        "settings.cfg of --user-config, which are copied and not changed (default: vanilla)",
    )
    run.add_argument(
        "--user-config",
        default=str(default_user_config()),
        help=f"OpenMW configuration folder for the modded profile (default: {default_user_config()})",
    )
    run.add_argument(
        "--data-local",
        default=str(default_data_local()),
        help=f"data-local folder for the modded profile, only read (default: {default_data_local()})",
    )
    run.add_argument("--label", required=True, help="name of this build in the results")
    run.add_argument("--out", help="results file (default: benchmark-results/LABEL.json)")
    run.add_argument("--scenario", action="append", default=[], help="run only this scenario; repeatable")
    run.add_argument("--repeats", type=int, default=3, help="measured runs per scenario (default: 3)")
    run.add_argument("--warmup", type=float, default=6, help="seconds before measuring each run (default: 6)")
    run.add_argument("--duration", type=float, default=20, help="seconds measured per run (default: 20)")
    run.add_argument(
        "--windowed",
        action="store_true",
        help="run in a window at --resolution instead of borderless fullscreen; on macOS this holds Metal to the "
        "display's refresh rate",
    )
    run.add_argument(
        "--resolution", type=parse_resolution, default=(1920, 1080), help="window size with --windowed (default: 1920x1080)"
    )
    run.add_argument(
        "--setting", action="append", default=[], help="extra setting as 'Section:key=value'; repeatable"
    )
    run.add_argument("--start-cell", default="Balmora", help="cell the new game starts in (default: Balmora)")
    run.add_argument(
        "--start-delay",
        type=float,
        default=15,
        help="seconds before the first scenario, so that macOS notifications such as Game Mode are gone (default: 15)",
    )
    run.add_argument(
        "--view-distance",
        type=float,
        default=163840,
        help="viewing distance in game units, with distant terrain and object paging on (default: 163840, 20 cells)",
    )
    run.add_argument("--timeout", type=float, help="seconds before the game is stopped")
    run.add_argument("--console", help="folder for the external console (scripts/openmw-console.py) during the run")
    run.add_argument("--osg-stats", help="also write OpenMW's OPENMW_OSG_STATS_FILE statistics to this file")
    run.add_argument("--keep-profile", action="store_true", help="keep the temporary profile and its logs")

    comparison = commands.add_parser("compare", help="compare results files; the first is the baseline")
    comparison.add_argument("results", nargs="+")
    comparison.add_argument(
        "--metric",
        default="fps",
        choices=["fps", "low1_fps", "mean_ms", "median_ms", "p95_ms", "p99_ms", "max_ms", "stutters", "warmup_max_ms"],
    )

    commands.add_parser("list", help="list the scenarios")

    args = parser.parse_args()
    if args.command == "list":
        for name in scenario_names():
            print(name)
        return 0
    if args.command == "compare":
        return compare(args)
    return run_benchmark(args)


if __name__ == "__main__":
    sys.exit(main())
