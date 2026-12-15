# Testing with coding agents

`scripts/openmw_agent` starts isolated test instances of the game and drives them through the external console
(`docs/openmw-external-console.md`). It is available three ways:

- **MCP server** (`scripts/openmw-mcp.py`): registered for Claude Code in `.mcp.json` and for Codex in
  `.codex/config.toml`, so both get the `openmw_*` tools in this repository. Codex reads the project file only when it
  trusts the repository. The server needs only Python 3.
- **CLI** (`scripts/openmw-agent.py`): the same operations from a shell.
- **Python** (`from openmw_agent import instance, console`, with `scripts` on `sys.path`).

## Instances

An instance is the game running on its own temporary profile, as `AGENTS.md` requires for runtime tests: a private
folder under `$TMPDIR/openmw-agent-<uid>` (or `$OPENMW_AGENT_HOME`) with the configuration, user data, an empty
`data-local` and the console folder. A SaveSpace build (`docs/savespace.md`) gets an empty SaveSpace folder there too,
so it is not logged in and leaves your cloud saves alone; set `SAVESPACE_HOME` to test with a test login. Instances have names, `default` unless given, so several can run at once.

- `vanilla` (the default profile) loads only `Morrowind.esm`, `Tribunal.esm` and `Bloodmoon.esm` with their archives,
  from `$OPENMW_VANILLA_DATA`, or else the first data folder in your `openmw.cfg` that holds `Morrowind.esm`.
  It also takes the `fallback=` values of your `openmw.cfg`, the game settings imported from `Morrowind.ini`; without
  them some weather lacks its cloud texture.
- `modded` loads the data folders, content files and fallback values of your `openmw.cfg`, your `settings.cfg`, and
  mods saved in your `data-local` folder. They are read, never changed.

By default an instance starts a new game in Balmora without character creation, in a 1280x720 window without sound,
using `build-metal/OpenMW.app`. It can instead stop at the main menu, start a new game with character creation, or
load a saved game. Extra data folders and content files can be added, for example a mod under development, and so can
settings as `Section:key=value`. Starting waits until a game is running (or the menu is up) and fails with the end of
the log if the game exits.

Stopping an instance ends the game and deletes its folder, unless asked to keep it.

## Tools

| MCP tool | CLI | What it does |
| --- | --- | --- |
| `openmw_start` | `start` | start an instance and wait until it is ready |
| `openmw_stop` | `stop` | stop it and delete its profile |
| `openmw_list` | `list`, `status` | instances, their process and game state (`nogame`, `running`, `ended`) |
| `openmw_lua` | `lua` | run Lua in the `player`, `global` or `menu` console context |
| `openmw_mwscript` | `mwscript` | run MWScript console commands, one per line |
| `openmw_screenshot` | `screenshot` | save the next frame, with or without the GUI, and return it as an image |
| `openmw_log` | `log` | the end of `openmw.log`, optionally filtered by a regex |

```sh
scripts/openmw-agent.py start
scripts/openmw-agent.py lua 'self.cell.name'
scripts/openmw-agent.py lua --context global 'print(#require("openmw.world").activeActors)'
scripts/openmw-agent.py mwscript 'coc "Vivec, Arena"'
scripts/openmw-agent.py screenshot --out /tmp/arena.png
scripts/openmw-agent.py log --pattern ' E\]'
scripts/openmw-agent.py stop
```

Lua output is what the console prints: a bare expression prints its value, while a chunk of several statements
prints nothing unless it calls `print`. Output is collected for one second after dispatch by default; raise `wait`
for slower work, or read the log. The output can include other clients' output, and errors appear in it rather than
failing the call.

Screenshots come from the Metal renderer and are the frame as drawn, at the window's size. The MCP tool returns a
JPEG scaled to `max_size` (1280 by default) and the path of the full-size PNG; without a path, screenshots are saved in
the instance's console folder. The OpenGL build answers screenshot requests with an error.

## Notes

- The game window opens on the desktop and may take focus when it starts. A minimized window can stop the game from
  processing requests.
- A request that timed out may still run. Check the game's state before repeating one with side effects.
- Anyone who can write to an instance's console folder can run commands in the game; the folders are private to your
  account.
