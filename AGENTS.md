# Repository instructions

## Runtime interaction

- Use the external console interface for runtime inspection and for sending MWScript or Lua commands. Do not open the in-game console or automate typing into it when the external interface can perform the action.
- Start the test instance with `OPENMW_CONSOLE_DIR` pointing to a fresh private temporary directory. Use `scripts/openmw-console.py` to send commands and read `output.log` for results, including asynchronous Lua output. See `docs/openmw-external-console.md` for usage and protocol details.
- An acknowledgement means the command was dispatched, not that it succeeded. Check output for results and errors; do not automatically replay timed-out commands.

## Isolated vanilla test profile

- For every runtime test, create a temporary configuration/profile and a separate temporary user-data directory for saves and screenshots. Keep the external console directory temporary as well.
- Launch with `--config` pointing to the temporary configuration directory and `--user-data` pointing to the temporary user-data directory. Use `replace=config` in the temporary `openmw.cfg` to skip the normal user configuration, and explicitly replace inherited `content`, `data`, `data-local`, `fallback-archive`, and `groundcover` lists as needed so mods cannot leak into the test.
- Enable exactly these three vanilla content files, in this order: `Morrowind.esm`, `Tribunal.esm`, `Bloodmoon.esm`. Use only the vanilla game data directory and the vanilla `Morrowind.bsa`, `Tribunal.bsa`, and `Bloodmoon.bsa` archives. Retain the engine's built-in resources and scripts needed for normal operation, including its Lua console handlers.
- Do not edit the user's normal OpenMW configuration, mod lists, settings, or saves. Do not load a modded save for a vanilla test. Remove temporary test directories after the test instance exits.

## Completing requests

- After finishing each user request, run the checks appropriate to the changes and commit the completed work with a descriptive commit message before sending the final response.
- Include any completed work still uncommitted from the preceding request. Review the diff before committing, preserve unrelated user work, and do not commit generated build artifacts, temporary profiles, saves, logs, or secrets.
- Report the commit hash and relevant validation in the final response. If a commit cannot be made, explain the blocker explicitly.
