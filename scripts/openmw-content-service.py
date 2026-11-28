#!/usr/bin/env python3
"""Install/start the local OpenMW content server as a macOS user LaunchAgent."""
import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data', type=Path, required=True)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--local-data', type=Path)
    parser.add_argument('--port', type=int, default=8765)
    parser.add_argument('--name', default='OpenMW Content')
    args = parser.parse_args()
    server = Path(__file__).resolve().with_name('openmw-content-server.py')
    state = Path.home() / 'Library/Application Support/OpenMW Content Server'
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    arguments = [sys.executable, str(server), '--data', str(args.data.resolve(strict=True)),
                 '--config', str(args.config.resolve(strict=True)), '--state', str(state),
                 '--port', str(args.port), '--name', args.name]
    if args.local_data:
        arguments += ['--local-data', str(args.local_data.resolve(strict=True))]
    agent = Path.home() / 'Library/LaunchAgents/org.openmw.content-server.plist'
    agent.parent.mkdir(parents=True, exist_ok=True)
    metadata = dict(Label='org.openmw.content-server', ProgramArguments=arguments, RunAtLoad=True,
                    KeepAlive=dict(SuccessfulExit=False), ThrottleInterval=15,
                    StandardOutPath=str(state / 'server.log'), StandardErrorPath=str(state / 'error.log'),
                    WorkingDirectory=str(server.parent.parent))
    if agent.exists():
        subprocess.run(['launchctl', 'bootout', f'gui/{os.getuid()}', str(agent)], check=False)
    with agent.open('wb') as output:
        plistlib.dump(metadata, output)
    subprocess.run(['launchctl', 'bootstrap', f'gui/{os.getuid()}', str(agent)], check=True)
    print(f'Installed {agent}\nLogs: {state}\nThe server becomes discoverable after indexing both profiles.')


if __name__ == '__main__':
    main()
