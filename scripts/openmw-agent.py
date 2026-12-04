#!/usr/bin/env python3
"""Start, drive and stop isolated OpenMW test instances. See docs/agent-testing.md.

    openmw-agent.py start                       # vanilla, new game in Balmora, 1280x720 window
    openmw-agent.py lua 'self.cell.name'
    openmw-agent.py lua --context global 'return #require("openmw.world").activeActors'
    openmw-agent.py mwscript 'player->GetPos x'
    openmw-agent.py screenshot --out shot.png
    openmw-agent.py log --pattern ' E\\]'
    openmw-agent.py stop
"""

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from openmw_agent import instance as instances  # noqa: E402
from openmw_agent.console import ConsoleError  # noqa: E402


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--name", default="default", help="instance name (default: default)")
    commands = parser.add_subparsers(dest="command", required=True)

    start = commands.add_parser("start", help="start an instance and wait until it is ready")
    start.add_argument("--profile", choices=["vanilla", "modded"], default="vanilla")
    start.add_argument("--start-cell", default="Balmora")
    start.add_argument("--menu", action="store_true", help="stop at the main menu")
    start.add_argument("--new-game", action="store_true", help="start with character creation")
    start.add_argument("--save", help="saved game to load")
    start.add_argument("--data", help="vanilla Data Files folder (default: $OPENMW_VANILLA_DATA or found in openmw.cfg)")
    start.add_argument("--mod", action="append", default=[], help="extra data folder; repeatable")
    start.add_argument("--content", action="append", default=[], help="extra content file; repeatable")
    start.add_argument("--setting", action="append", default=[], help="'Section:key=value'; repeatable")
    start.add_argument("--size", default="1280x720", help="window size (default: 1280x720)")
    start.add_argument("--fullscreen", action="store_true")
    start.add_argument("--sound", action="store_true")
    start.add_argument("--openmw", help="OpenMW.app or binary (default: build-metal/OpenMW.app)")
    start.add_argument("--timeout", type=float, default=180)

    stop = commands.add_parser("stop", help="stop an instance and delete its profile")
    stop.add_argument("--keep", action="store_true", help="keep the profile folder")

    commands.add_parser("list", help="list instances")
    commands.add_parser("status", help="show an instance's game state")

    lua = commands.add_parser("lua", help="run a Lua chunk; reads stdin without an argument")
    lua.add_argument("code", nargs="?")
    lua.add_argument("--context", choices=["player", "global", "menu"], default="player")
    lua.add_argument("--wait", type=float, default=1.0, help="seconds to collect output")

    mwscript = commands.add_parser("mwscript", help="run MWScript lines; reads stdin without an argument")
    mwscript.add_argument("code", nargs="?")
    mwscript.add_argument("--wait", type=float, default=1.0)

    screenshot = commands.add_parser("screenshot", help="save the next frame (Metal build)")
    screenshot.add_argument("--out", help="image path (default: a new file in the console folder)")
    screenshot.add_argument("--no-gui", action="store_true", help="only the 3D scene")

    log = commands.add_parser("log", help="print the end of openmw.log")
    log.add_argument("--lines", type=int, default=80)
    log.add_argument("--pattern", help="case-insensitive regex filter")

    args = parser.parse_args()
    if args.command == "start":
        width, _, height = args.size.partition("x")
        started = instances.start(
            name=args.name,
            profile=args.profile,
            openmw=args.openmw,
            start_cell=args.start_cell,
            menu=args.menu,
            new_game=args.new_game,
            save=args.save,
            data=args.data,
            mods=args.mod,
            content=args.content,
            settings=args.setting,
            width=int(width),
            height=int(height),
            fullscreen=args.fullscreen,
            sound=args.sound,
            timeout=args.timeout,
        )
        print(json.dumps(started.describe(), indent=1))
    elif args.command == "stop":
        stopped = instances.stop(args.name, keep=args.keep)
        print(f"Stopped {stopped.name}" + (f"; kept {stopped.root}" if args.keep else ""))
    elif args.command == "list":
        for item in instances.list_instances():
            info = item.describe()
            print(f"{info['name']}: {'running' if info['alive'] else 'stopped'}, pid {info['pid']}, {info['root']}")
    elif args.command == "status":
        item = instances.get(args.name)
        info = item.describe()
        if info["alive"]:
            info.update(item.console.status())
        print(json.dumps(info, indent=1))
    elif args.command in ("lua", "mwscript"):
        code = args.code if args.code is not None else sys.stdin.read()
        console = instances.get(args.name).console
        context = args.context if args.command == "lua" else "player"
        print(console.run(args.command, code, context=context, wait=args.wait), end="")
    elif args.command == "screenshot":
        print(instances.get(args.name).console.screenshot(args.out, gui=not args.no_gui))
    elif args.command == "log":
        print(instances.get(args.name).log_tail(args.lines, args.pattern))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (instances.InstanceError, ConsoleError, TimeoutError, OSError) as error:
        print(f"openmw-agent: {error}", file=sys.stderr)
        sys.exit(1)
