"""Isolated OpenMW test instances, following the test profile rules in AGENTS.md.

Each instance lives in its own private folder with a temporary configuration, user data, data-local and console
folder. Nothing in the user's own configuration, mods or saves is changed; the modded profile only reads them.
"""

import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from .console import Console, ConsoleError

REPO = Path(__file__).resolve().parents[2]
DEFAULT_APP = REPO / "build-metal" / "OpenMW.app"
VANILLA_CONTENT = ["Morrowind.esm", "Tribunal.esm", "Bloodmoon.esm"]
VANILLA_ARCHIVES = ["Morrowind.bsa", "Tribunal.bsa", "Bloodmoon.bsa"]
# Keys copied from the user's openmw.cfg for the modded profile. Launch options such as skip-menu or start, config
# includes and data-local are left out.
MODDED_KEYS = {"data", "content", "fallback", "fallback-archive", "groundcover", "encoding"}
NAME_PATTERN = re.compile(r"[A-Za-z0-9_-]{1,40}")


class InstanceError(RuntimeError):
    pass


def state_root():
    root = Path(os.environ.get("OPENMW_AGENT_HOME") or Path(tempfile.gettempdir()) / f"openmw-agent-{os.getuid()}")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    return root


def user_config_dir():
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Preferences" / "openmw"
    if sys.platform == "win32":
        return Path(os.environ.get("USERPROFILE", Path.home())) / "Documents" / "My Games" / "OpenMW"
    return Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "openmw"


def user_data_local():
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "openmw" / "data"
    if sys.platform == "win32":
        return user_config_dir() / "data"
    return Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local" / "share")) / "openmw" / "data"


def cfg_quote(path):
    return '"' + str(path).replace("&", "&&").replace('"', '&"') + '"'


def cfg_unquote(value):
    value = value.strip()
    if not value.startswith('"'):
        return value
    result = []
    i = 1
    while i < len(value):
        c = value[i]
        if c == "&" and i + 1 < len(value):
            result.append(value[i + 1])
            i += 2
            continue
        if c == '"':
            break
        result.append(c)
        i += 1
    return "".join(result)


def user_cfg_lines(user_config):
    path = user_config / "openmw.cfg"
    if not path.is_file():
        raise InstanceError(f"No openmw.cfg in {user_config}")
    return path.read_text(errors="replace").splitlines()


def find_vanilla_data(user_config=None):
    """The vanilla Data Files folder: $OPENMW_VANILLA_DATA, or the first data folder in the user's openmw.cfg that
    holds Morrowind.esm and Morrowind.bsa."""
    if os.environ.get("OPENMW_VANILLA_DATA"):
        return Path(os.environ["OPENMW_VANILLA_DATA"]).expanduser()
    try:
        lines = user_cfg_lines(user_config or user_config_dir())
    except InstanceError:
        lines = []
    for line in lines:
        if line.startswith("data="):
            folder = Path(cfg_unquote(line[len("data="):]))
            if (folder / "Morrowind.esm").is_file() and (folder / "Morrowind.bsa").is_file():
                return folder
    raise InstanceError("Set OPENMW_VANILLA_DATA to the vanilla 'Data Files' folder")


def vanilla_fallbacks(user_config):
    """The fallback= lines of the user's openmw.cfg, which the launcher or the wizard imports from Morrowind.ini."""
    try:
        lines = user_cfg_lines(user_config)
    except InstanceError:
        return []
    return [line.strip() for line in lines if line.startswith("fallback=")]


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


def parse_setting(text):
    match = re.fullmatch(r"([^:]+):([^=]+)=(.*)", text)
    if not match:
        raise InstanceError(f"Expected Section:key=value, got {text!r}")
    return tuple(part.strip() for part in match.groups())


def find_binary(openmw=None):
    path = Path(openmw).expanduser().resolve() if openmw else DEFAULT_APP
    if path.suffix == ".app":
        path = path / "Contents" / "MacOS" / "openmw"
    if not path.is_file():
        raise InstanceError(f"Not an OpenMW binary: {path}. Build it first, or pass the path of OpenMW.app.")
    return path


def is_alive(pid, config_dir):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return False
    # Guard against a reused process id.
    command = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout
    return str(config_dir) in command


class Instance:
    def __init__(self, root):
        self.root = Path(root)
        self.info = json.loads((self.root / "instance.json").read_text())

    name = property(lambda self: self.info["name"])
    pid = property(lambda self: self.info["pid"])
    config_dir = property(lambda self: self.root / "config")
    console_dir = property(lambda self: self.root / "console")
    log = property(lambda self: self.root / "config" / "openmw.log")

    @property
    def console(self):
        return Console(self.console_dir)

    def alive(self):
        return is_alive(self.pid, self.config_dir)

    def describe(self):
        info = dict(self.info)
        info.update(
            {
                "alive": self.alive(),
                "root": str(self.root),
                "console": str(self.console_dir),
                "log": str(self.log),
                "screenshots": str(self.console_dir),
            }
        )
        return info

    def log_tail(self, lines=80, pattern=None):
        if not self.log.exists():
            return ""
        text = self.log.read_text(errors="replace").splitlines()
        if pattern:
            regex = re.compile(pattern, re.IGNORECASE)
            text = [line for line in text if regex.search(line)]
        return "\n".join(text[-lines:])


def instance_root(name):
    if not NAME_PATTERN.fullmatch(name):
        raise InstanceError("Instance names use letters, digits, - and _ (up to 40)")
    return state_root() / name


def get(name="default"):
    root = instance_root(name)
    if not (root / "instance.json").is_file():
        raise InstanceError(f"No instance named {name}; start one first")
    return Instance(root)


def list_instances():
    result = []
    for path in sorted(state_root().glob("*/instance.json")):
        try:
            result.append(Instance(path.parent))
        except (OSError, ValueError):
            continue
    return result


def write_profile(root, profile, data, user_config, data_local, mods, content, width, height, fullscreen, settings):
    config_dir = root / "config"
    local = root / "data-local"
    for folder in (config_dir, root / "user-data", local):
        folder.mkdir(parents=True)
    (root / "console").mkdir(mode=0o700)

    lines = [
        "replace=config",
        "replace=content",
        "replace=fallback-archive",
        "replace=groundcover",
        # The app bundle's openmw.cfg points data-local at the user's real data folder.
        "replace=data-local",
    ]
    if profile == "modded":
        lines.append(f"data-local={cfg_quote(data_local)}")
        for line in user_cfg_lines(user_config):
            key = line.split("=", 1)[0].strip()
            if "=" in line and not line.lstrip().startswith("#") and key in MODDED_KEYS:
                lines.append(line.strip())
    elif profile == "vanilla":
        lines.append(f"data-local={cfg_quote(local)}")
        missing = [name for name in VANILLA_CONTENT + VANILLA_ARCHIVES if not (data / name).is_file()]
        if missing:
            raise InstanceError(f"{data} is missing {', '.join(missing)}")
        lines.append(f"data={cfg_quote(data)}")
        lines += [f"fallback-archive={name}" for name in VANILLA_ARCHIVES]
        lines += [f"content={name}" for name in VANILLA_CONTENT]
        # The game settings imported from Morrowind.ini. Without them the bundle's defaults apply, which lack some
        # weather textures (the ash storm and Bloodmoon skies then render with a missing texture).
        lines += vanilla_fallbacks(user_config)
    else:
        raise InstanceError(f"Unknown profile {profile}")
    for folder in mods:
        folder = Path(folder).expanduser().resolve()
        if not folder.is_dir():
            raise InstanceError(f"Not a folder: {folder}")
        lines.append(f"data={cfg_quote(folder)}")
    lines += [f"content={name}" for name in content]
    (config_dir / "openmw.cfg").write_text("\n".join(lines) + "\n")

    overrides = {
        "Video": {
            "resolution x": width,
            "resolution y": height,
            "window mode": 1 if fullscreen else 2,
        },
    }
    for text in settings:
        section, key, value = parse_setting(text)
        overrides.setdefault(section, {})[key] = value
    base = ""
    if profile == "modded" and (user_config / "settings.cfg").is_file():
        base = (user_config / "settings.cfg").read_text(errors="replace")
    (config_dir / "settings.cfg").write_text(merge_settings(base, overrides))


def start(
    name="default",
    profile="vanilla",
    openmw=None,
    start_cell="Balmora",
    menu=False,
    new_game=False,
    save=None,
    data=None,
    user_config=None,
    data_local=None,
    mods=(),
    content=(),
    width=1280,
    height=720,
    fullscreen=False,
    settings=(),
    sound=False,
    timeout=180.0,
    arguments=(),
):
    """Starts the game on a new isolated profile and waits until it accepts requests and, unless menu is set,
    a game is running. arguments are extra command-line options for the game. Returns the Instance."""
    binary = find_binary(openmw)
    root = instance_root(name)
    if (root / "instance.json").is_file():
        existing = Instance(root)
        if existing.alive():
            raise InstanceError(f"Instance {name} is already running (pid {existing.pid}); stop it first")
    if root.exists():
        shutil.rmtree(root)
    root.mkdir(mode=0o700)

    user_config = Path(user_config).expanduser() if user_config else user_config_dir()
    data_local = Path(data_local).expanduser() if data_local else user_data_local()
    data = Path(data).expanduser().resolve() if data else (find_vanilla_data(user_config) if profile == "vanilla" else None)
    try:
        write_profile(
            root, profile, data, user_config, data_local, mods, content, width, height, fullscreen, settings
        )
    except Exception:
        shutil.rmtree(root, ignore_errors=True)
        raise

    command = [str(binary), "--config", str(root / "config"), "--user-data", str(root / "user-data")]
    if save:
        command += ["--load-savegame", str(Path(save).expanduser().resolve())]
    elif not menu:
        # Without --new-game, a skipped menu starts a new game without character creation.
        command += ["--skip-menu"]
        if new_game:
            command += ["--new-game"]
        if start_cell:
            command += ["--start", start_cell]
    if not sound:
        command.append("--no-sound")
    command += list(arguments)

    env = dict(os.environ)
    env["OPENMW_CONSOLE_DIR"] = str(root / "console")
    # Without its own SaveSpace folder, a SaveSpace build would sync the empty test saves with the user's account.
    # An explicit SAVESPACE_HOME is kept, for testing with a test login (docs/savespace.md).
    if not env.get("SAVESPACE_HOME"):
        env["SAVESPACE_HOME"] = str(root / "savespace")
    with open(root / "stdout.log", "wb") as stdout:
        process = subprocess.Popen(
            command, stdout=stdout, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env,
            start_new_session=True,
        )
    info = {
        "name": name,
        "pid": process.pid,
        "binary": str(binary),
        "profile": profile,
        "command": command,
        "started": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "mode": "menu" if menu and not save else ("save" if save else "game"),
    }
    (root / "instance.json").write_text(json.dumps(info, indent=1) + "\n")
    instance = Instance(root)
    try:
        wait_until_ready(instance, process, timeout, want_game=not menu or bool(save))
    except Exception:
        stop_process(process.pid, root / "config")
        raise
    return instance


def wait_until_ready(instance, process, timeout, want_game):
    deadline = time.monotonic() + timeout
    console = instance.console
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise InstanceError(
                f"OpenMW exited with code {process.returncode} while starting. Last log lines:\n"
                + instance.log_tail(25)
            )
        if console.available():
            try:
                state = console.status(timeout=2).get("state")
            except (TimeoutError, ConsoleError):
                state = None
            if state == "running" or (state == "nogame" and not want_game):
                return
        time.sleep(0.5)
    raise InstanceError(f"OpenMW did not get ready within {timeout:g} s. Last log lines:\n" + instance.log_tail(25))


def stop_process(pid, config_dir, timeout=20.0):
    if not is_alive(pid, config_dir):
        return
    os.kill(pid, signal.SIGTERM)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not is_alive(pid, config_dir):
            return
        time.sleep(0.25)
    os.kill(pid, signal.SIGKILL)


def stop(name="default", keep=False):
    """Stops the game and removes the instance folder unless keep is set."""
    instance = get(name)
    stop_process(instance.pid, instance.config_dir)
    if not keep:
        shutil.rmtree(instance.root, ignore_errors=True)
    return instance
