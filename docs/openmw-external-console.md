# External console

Start OpenMW with `OPENMW_CONSOLE_DIR` pointing at an existing private directory.
The interface is disabled when the variable is unset. For example, on macOS:

```sh
export OPENMW_CONSOLE_DIR="$(mktemp -d)"
./build-metal/OpenMW.app/Contents/MacOS/openmw
```

Keep the directory path for use in another terminal:

```sh
python3 scripts/openmw-console.py --directory /path/to/directory 'player->GetPos x'
python3 scripts/openmw-console.py --directory /path/to/directory --language lua 'self.object.position'
python3 scripts/openmw-console.py --directory /path/to/directory --language lua --context menu '1 + 2'
python3 scripts/openmw-console.py --directory /path/to/directory --language lua --context global 'print("hello")'
```

The client also accepts source on stdin. MWScript input runs one nonempty line at
a time; Lua input is a single chunk and can span multiple lines. The Lua contexts
are the existing built-in console environments, with the same APIs and permissions.
Player and global contexts require a loaded game and the built-in console scripts.
The console stays hidden and gameplay continues. Lua requests select the requested
console context; MWScript requests return to MWScript mode. `--language console`
sends raw input in the current mode, including custom Lua console modes.
The implicit object is the console's currently selected object; MWScript can also
use explicit references such as `player->`.

The client prints console output collected for half a second after dispatch.
Use `--output-wait SECONDS` for a longer interval, `--follow` to keep watching,
or `tail -f /path/to/directory/output.log`. This log includes **all** console
messages, including delayed Lua output, so simultaneous clients share output.
A successful client exit acknowledges dispatch, not script success or completion;
compiler/runtime errors appear in the output. Commands are processed one per
frame, on the game thread. A minimized window may stop processing requests.
A timeout does not cancel a request; do not blindly retry commands with effects.

## File protocol

To use another tool, atomically rename a UTF-8 file to a unique `*.command` file
inside the directory. Its first line is `mwscript` (force MWScript mode) or
`console` (use the current mode); the remaining bytes are the command. Files are
processed in filename order, one per frame, with a 1 MiB size limit. For Lua,
send `mwscript\nlua player` (or `menu`/`global`), wait for acknowledgement, then
send `console\n` followed by the Lua source. Lua mode changes take effect between
requests.

Two more first lines do not run console input:

- `status` replies `ok` and `state=nogame`, `state=running` or `state=ended` on separate lines, from any state.
- `screenshot` (with the GUI) or `screenshot scene` (the 3D scene only) writes the next drawn frame to the path on
  the second line, or to a new `screenshot-N.png` in the directory when it is empty. A relative path is relative to
  the directory, and the extension picks the format. The reply, `written <path>` or `error: ...`, is published once
  the file is complete. The Metal build supports screenshots; other renderers reply with an error.

After dispatch the engine removes the request and atomically publishes the same
filename with a `.reply` extension, containing `dispatched\n`, or `error: ...\n`
for a malformed request. The client removes the reply after reading it. Script
results and errors are appended as UTF-8 console text to `output.log`.

Use a fresh directory for each engine instance and remove it after exiting.
Anyone who can write to it can execute console commands with the game's privileges;
keep it private to your account. Pending requests in a reused directory will run
on startup. Do not share a directory between engine instances or use simultaneous
clients that change Lua contexts.
