"""Client for the external console file protocol (docs/openmw-external-console.md)."""

import time
import uuid
from pathlib import Path


class ConsoleError(RuntimeError):
    pass


class Console:
    def __init__(self, directory):
        self.directory = Path(directory)

    @property
    def output_log(self):
        return self.directory / "output.log"

    def available(self):
        return self.output_log.is_file()

    def request(self, mode, body="", timeout=10.0):
        """Sends one request and returns the engine's reply. Raises ConsoleError for an error reply.

        A timed-out request may still run later; never replay one automatically.
        """
        name = f"{time.time_ns():020d}-{uuid.uuid4().hex}"
        request = self.directory / (name + ".command")
        temporary = self.directory / (name + ".tmp")
        reply = self.directory / (name + ".reply")
        temporary.write_text(mode + "\n" + body, encoding="utf-8")
        temporary.replace(request)
        deadline = time.monotonic() + timeout
        while not reply.exists():
            if time.monotonic() >= deadline:
                raise TimeoutError(
                    f"No reply to the {mode} request within {timeout:g} s; it may still run. "
                    "A minimized or hidden window can stop the game from processing requests."
                )
            time.sleep(0.02)
        result = reply.read_text(encoding="utf-8")
        reply.unlink()
        if result.startswith("error:"):
            raise ConsoleError(result[len("error:"):].strip())
        return result

    def status(self, timeout=5.0):
        """Returns {'state': 'nogame' | 'running' | 'ended'}."""
        lines = self.request("status", timeout=timeout).splitlines()
        return dict(line.split("=", 1) for line in lines[1:] if "=" in line)

    def screenshot(self, path=None, gui=True, timeout=20.0):
        """Writes the next frame to path (default: a new file in the console directory) and returns its path."""
        mode = "screenshot" if gui else "screenshot scene"
        reply = self.request(mode, str(path) if path else "", timeout=timeout)
        if not reply.startswith("written "):
            raise ConsoleError(f"Unexpected reply: {reply.strip()}")
        return Path(reply[len("written "):].strip())

    def run(self, language, code, context="player", wait=0.5, timeout=10.0, until=None):
        """Runs MWScript (one request per nonempty line) or a Lua chunk and returns the console output collected
        for `wait` seconds after dispatch. With `until`, collection goes on past `wait`, for up to `timeout` seconds,
        until the output contains that text. The output includes errors; it is not specific to this request when
        other clients are active."""
        if not code.strip():
            raise ConsoleError("The command is empty")
        with self.output_log.open(encoding="utf-8", errors="replace") as output:
            output.seek(0, 2)
            if language == "lua":
                self.request("mwscript", "lua " + context, timeout)
                # A new request is processed on the next frame, after Lua's queued mode change.
                self.request("console", code, timeout)
            elif language == "mwscript":
                for line in code.splitlines():
                    if line.strip():
                        self.request("mwscript", line, timeout)
            else:
                raise ConsoleError(f"Unknown language {language}")
            start = time.monotonic()
            text = []
            while True:
                chunk = output.read()
                if chunk:
                    text.append(chunk)
                elapsed = time.monotonic() - start
                if elapsed >= wait and (until is None or until in "".join(text) or elapsed >= timeout):
                    break
                time.sleep(0.02)
            return "".join(text)
