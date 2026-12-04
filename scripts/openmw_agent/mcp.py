"""MCP server over stdio for OpenMW test instances. Needs only the Python standard library.

Claude Code loads it from .mcp.json and Codex from .codex/config.toml in this repository.
"""

import base64
import json
import shutil
import subprocess
import sys
import tempfile
import traceback
from pathlib import Path

from . import instance as instances
from .console import ConsoleError

SERVER_INFO = {"name": "openmw", "version": "1.0.0"}
DEFAULT_PROTOCOL = "2025-06-18"

INSTRUCTIONS = """Drives isolated OpenMW test instances of the build in this repository (build-metal by default).
Start an instance with openmw_start, then use openmw_lua or openmw_mwscript to inspect and change the game,
openmw_screenshot to see it, and openmw_log to read the engine log. Stop it with openmw_stop when done.
Instances never change the user's own configuration, mods or saves. A request that timed out may still run:
check before repeating one with side effects. Lua player and global contexts need a running game."""

NAME = {"type": "string", "description": "Instance name (default: default)."}

TOOLS = [
    {
        "name": "openmw_start",
        "description": (
            "Start OpenMW on a new isolated profile and wait until it is ready. By default: vanilla Morrowind, "
            "Tribunal and Bloodmoon, a new game in Balmora without character creation, in a 1280x720 window, "
            "without sound. Fails if an instance with this name is running."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": NAME,
                "profile": {
                    "type": "string",
                    "enum": ["vanilla", "modded"],
                    "description": "vanilla: the three vanilla content files only. modded: the user's own data "
                    "folders, content list and settings.cfg, read and not changed.",
                },
                "start_cell": {"type": "string", "description": "Cell for the new game (default: Balmora)."},
                "menu": {"type": "boolean", "description": "Stop at the main menu instead of starting a game."},
                "new_game": {
                    "type": "boolean",
                    "description": "Start a new game with character creation, as a player would.",
                },
                "save": {"type": "string", "description": "Path of a saved game to load instead."},
                "mods": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Extra data folders, for example a mod being developed.",
                },
                "content": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Extra content files (.esp, .omwaddon, .omwscripts) from those folders.",
                },
                "settings": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Settings as 'Section:key=value', for example 'Shadows:enable shadows=true'.",
                },
                "width": {"type": "integer"},
                "height": {"type": "integer"},
                "fullscreen": {"type": "boolean"},
                "openmw": {"type": "string", "description": "Another OpenMW.app or binary to run."},
                "timeout": {"type": "number", "description": "Seconds to wait for startup (default: 180)."},
            },
        },
    },
    {
        "name": "openmw_stop",
        "description": "Stop an instance and delete its temporary profile unless keep is set.",
        "inputSchema": {
            "type": "object",
            "properties": {"name": NAME, "keep": {"type": "boolean"}},
        },
    },
    {
        "name": "openmw_list",
        "description": "List instances with their state, process, log and console folder.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "openmw_lua",
        "description": (
            "Run a Lua chunk in the in-game Lua console and return the console output. Expressions print their "
            "value. player context: openmw.self, camera, ui, nearby. global: openmw.world, full write access. "
            "menu: openmw.menu, works without a game. Libraries must be required, e.g. "
            "local types = require('openmw.types')."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "code": {"type": "string"},
                "context": {"type": "string", "enum": ["player", "global", "menu"]},
                "wait": {
                    "type": "number",
                    "description": "Seconds to collect output after dispatch (default: 1). Raise for slow work.",
                },
                "name": NAME,
            },
            "required": ["code"],
        },
    },
    {
        "name": "openmw_mwscript",
        "description": (
            "Run MWScript console commands, one per line (for example 'player->GetPos x' or 'coc Balmora'), "
            "and return the console output."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"command": {"type": "string"}, "wait": {"type": "number"}, "name": NAME},
            "required": ["command"],
        },
    },
    {
        "name": "openmw_screenshot",
        "description": (
            "Capture the next frame the game draws and return it as an image (scaled down to max_size), with the "
            "path of the full-size PNG. Metal build only."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "gui": {"type": "boolean", "description": "Include the GUI (default: true)."},
                "max_size": {"type": "integer", "description": "Longest side of the returned image (default 1280)."},
                "path": {"type": "string", "description": "Where to save the full-size image."},
                "name": NAME,
            },
        },
    },
    {
        "name": "openmw_log",
        "description": "Return the last lines of the instance's openmw.log, optionally only those matching a regex.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "lines": {"type": "integer", "description": "Default: 80."},
                "pattern": {"type": "string", "description": "Case-insensitive regex, e.g. ' E\\\\]|error'."},
                "name": NAME,
            },
        },
    },
]


def text(value):
    return {"type": "text", "text": value if isinstance(value, str) else json.dumps(value, indent=1)}


def scaled_image(path, max_size):
    """JPEG bytes of the image with its longest side at most max_size, using macOS sips when available."""
    if shutil.which("sips"):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder) / "image.jpg"
            subprocess.run(
                ["sips", "-s", "format", "jpeg", "-s", "formatOptions", "80", "-Z", str(max_size), str(path),
                 "--out", str(out)],
                check=True,
                capture_output=True,
            )
            return out.read_bytes(), "image/jpeg"
    return Path(path).read_bytes(), "image/png"


def call_tool(name, args):
    instance_name = args.get("name") or "default"
    if name == "openmw_start":
        started = instances.start(
            name=instance_name,
            profile=args.get("profile", "vanilla"),
            openmw=args.get("openmw"),
            start_cell=args.get("start_cell", "Balmora"),
            menu=args.get("menu", False),
            new_game=args.get("new_game", False),
            save=args.get("save"),
            mods=args.get("mods", []),
            content=args.get("content", []),
            settings=args.get("settings", []),
            width=args.get("width", 1280),
            height=args.get("height", 720),
            fullscreen=args.get("fullscreen", False),
            timeout=args.get("timeout", 180),
        )
        return [text(started.describe())]
    if name == "openmw_stop":
        stopped = instances.stop(instance_name, keep=args.get("keep", False))
        return [text(f"Stopped {stopped.name}" + (f"; kept {stopped.root}" if args.get("keep") else ""))]
    if name == "openmw_list":
        result = []
        for item in instances.list_instances():
            info = item.describe()
            if info["alive"]:
                try:
                    info["state"] = item.console.status(timeout=3).get("state")
                except (TimeoutError, ConsoleError, OSError) as error:
                    info["state"] = f"unknown ({error})"
            result.append(info)
        return [text(result or "No instances")]

    target = instances.get(instance_name)
    if name == "openmw_log":
        return [text(target.log_tail(args.get("lines", 80), args.get("pattern")) or "(empty)")]
    if not target.alive():
        raise instances.InstanceError(f"Instance {instance_name} is not running. Last log lines:\n" + target.log_tail(20))
    if name == "openmw_lua":
        output = target.console.run(
            "lua", args["code"], context=args.get("context", "player"), wait=args.get("wait", 1.0)
        )
        return [text(output or "(no output)")]
    if name == "openmw_mwscript":
        output = target.console.run("mwscript", args["command"], wait=args.get("wait", 1.0))
        return [text(output or "(no output)")]
    if name == "openmw_screenshot":
        path = target.console.screenshot(args.get("path"), gui=args.get("gui", True))
        data, mime = scaled_image(path, args.get("max_size", 1280))
        return [
            {"type": "image", "data": base64.b64encode(data).decode("ascii"), "mimeType": mime},
            text(f"Full-size screenshot: {path}"),
        ]
    raise ValueError(f"Unknown tool {name}")


def handle(message):
    method = message.get("method")
    params = message.get("params") or {}
    if method == "initialize":
        return {
            "protocolVersion": params.get("protocolVersion", DEFAULT_PROTOCOL),
            "capabilities": {"tools": {}},
            "serverInfo": SERVER_INFO,
            "instructions": INSTRUCTIONS,
        }
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "tools/call":
        try:
            return {"content": call_tool(params.get("name"), params.get("arguments") or {})}
        except (instances.InstanceError, ConsoleError, TimeoutError, OSError, ValueError, KeyError) as error:
            return {"content": [text(f"{type(error).__name__}: {error}")], "isError": True}
    raise LookupError(method)


def main():
    out = sys.stdout
    # Anything else printed to stdout would corrupt the protocol.
    sys.stdout = sys.stderr
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            continue
        if "id" not in message:
            continue  # notifications, such as notifications/initialized
        response = {"jsonrpc": "2.0", "id": message["id"]}
        try:
            response["result"] = handle(message)
        except LookupError as error:
            response["error"] = {"code": -32601, "message": f"Method not found: {error}"}
        except Exception as error:  # Keep serving after an unexpected failure.
            traceback.print_exc()
            response["error"] = {"code": -32603, "message": str(error)}
        out.write(json.dumps(response) + "\n")
        out.flush()
    return 0
