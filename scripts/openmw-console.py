#!/usr/bin/env python3
"""Send commands to an OpenMW instance started with OPENMW_CONSOLE_DIR."""

import argparse
import os
from pathlib import Path
import sys
import time
import uuid


def send(directory, mode, command, timeout):
    name = f"{time.time_ns():020d}-{uuid.uuid4().hex}"
    request = directory / (name + ".command")
    temporary = directory / (name + ".tmp")
    reply = directory / (name + ".reply")
    temporary.write_text(mode + "\n" + command, encoding="utf-8")
    temporary.replace(request)
    deadline = time.monotonic() + timeout
    while not reply.exists():
        if time.monotonic() >= deadline:
            # Never replay a timed-out command automatically: it may already have run.
            raise TimeoutError(f"No acknowledgement for {request}; execution status is unknown")
        time.sleep(0.02)
    result = reply.read_text(encoding="utf-8")
    reply.unlink()
    if result != "dispatched\n":
        raise RuntimeError(result.strip())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", nargs="?", help="command, or read UTF-8 source from stdin")
    parser.add_argument("--directory", default=os.environ.get("OPENMW_CONSOLE_DIR"))
    parser.add_argument("--language", choices=("mwscript", "lua", "console"), default="mwscript")
    parser.add_argument("--context", choices=("player", "menu", "global"), default="player")
    parser.add_argument("--timeout", type=float, default=10, help="acknowledgement timeout in seconds")
    parser.add_argument("--output-wait", type=float, default=0.5, help="seconds to collect asynchronous output")
    parser.add_argument("--follow", action="store_true", help="keep streaming console output until Ctrl-C")
    args = parser.parse_args()
    if not args.directory:
        parser.error("set OPENMW_CONSOLE_DIR or pass --directory")
    if args.timeout <= 0 or args.output_wait < 0:
        parser.error("timeout must be positive and output-wait must be nonnegative")
    directory = Path(args.directory)
    if not (directory / "output.log").is_file():
        parser.error("output.log not found; start OpenMW with this command directory first")
    command = args.command if args.command is not None else sys.stdin.read()
    if not command.strip():
        parser.error("command is empty")
    with (directory / "output.log").open(encoding="utf-8", errors="replace") as output:
        output.seek(0, 2)
        if args.language == "lua":
            send(directory, "mwscript", "lua " + args.context, args.timeout)
            # A new request is processed on the next frame, after Lua's queued mode change.
            send(directory, "console", command, args.timeout)
        elif args.language == "mwscript":
            for line in command.splitlines():
                if line.strip():
                    send(directory, "mwscript", line, args.timeout)
        else:
            send(directory, "console", command, args.timeout)
        deadline = time.monotonic() + args.output_wait
        while True:
            text = output.read()
            if text:
                print(text, end="", flush=True)
            if not args.follow and time.monotonic() >= deadline:
                break
            time.sleep(0.02)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, TimeoutError) as error:
        print(f"openmw-console: {error}", file=sys.stderr)
        sys.exit(1)
