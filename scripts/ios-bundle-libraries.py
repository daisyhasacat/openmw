#!/usr/bin/env python3
"""Embed a cross-built app's non-system dylibs as unsigned iOS frameworks."""
import argparse
import plistlib
import re
import shutil
import subprocess
from pathlib import Path


def dependencies(binary):
    output = subprocess.check_output(['otool', '-L', str(binary)], text=True)
    return [line.strip().split(' (', 1)[0] for line in output.splitlines()[1:] if line.startswith('\t')]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('prefix', type=Path, help='Matching iOS dependency installation prefix')
    args = parser.parse_args()
    bundle, prefix = args.bundle.resolve(), args.prefix.resolve()
    with (bundle / 'Info.plist').open('rb') as source:
        info = plistlib.load(source)
    executable = bundle / info['CFBundleExecutable']
    frameworks = bundle / 'Frameworks'
    frameworks.mkdir(exist_ok=True)
    queue = [executable]
    installed = {}
    replacements = {}
    binaries = []
    while queue:
        binary = queue.pop()
        if binary in binaries:
            continue
        binaries.append(binary)
        for dependency in dependencies(binary):
            if dependency.startswith(('/System/Library/', '/usr/lib/')):
                continue
            if dependency in installed:
                continue
            # A dependency's LC_ID_DYLIB is also printed by otool -L. Ignore the framework's own rewritten ID.
            if dependency.startswith('@rpath/') and dependency == installed.get(str(binary)):
                continue
            if dependency.startswith('@rpath/'):
                embedded = frameworks / dependency.removeprefix('@rpath/')
                if embedded.is_file():
                    queue.append(embedded)
                    continue
            name = Path(dependency).name
            candidates = [prefix / 'lib' / name, prefix / name]
            if dependency.startswith('/'):
                candidates.insert(0, Path(dependency))
            source = next((path.resolve() for path in candidates if path.is_file()), None)
            if source is None or not source.is_relative_to(prefix):
                raise RuntimeError(f'Cannot resolve {dependency} within {prefix}')
            if source not in installed:
                stem = source.name.removesuffix('.dylib')
                framework = frameworks / (stem + '.framework')
                framework.mkdir(exist_ok=True)
                destination = framework / stem
                shutil.copy2(source, destination)
                identifier = 'org.openmw.dependency.' + re.sub(r'[^a-zA-Z0-9.-]', '-', stem)
                metadata = dict(CFBundleExecutable=stem, CFBundleIdentifier=identifier, CFBundleName=stem,
                                CFBundlePackageType='FMWK', CFBundleVersion='1', CFBundleShortVersionString='1.0',
                                MinimumOSVersion=info.get('MinimumOSVersion', '17.0'))
                with (framework / 'Info.plist').open('wb') as target:
                    plistlib.dump(metadata, target)
                new_id = f'@rpath/{framework.name}/{stem}'
                installed[source] = new_id
                installed[str(destination)] = new_id
                subprocess.run(['install_name_tool', '-id', new_id, str(destination)], check=True)
                queue.append(destination)
            new_id = installed[source]
            installed[dependency] = new_id
            replacements[dependency] = new_id
    for binary in binaries:
        changes = []
        for dependency in dependencies(binary):
            if dependency in replacements:
                changes += ['-change', dependency, replacements[dependency]]
        if changes:
            subprocess.run(['install_name_tool', *changes, str(binary)], check=True)
    print(f'Embedded {len(binaries) - 1} dependency frameworks in {frameworks}; sign before device installation.')


if __name__ == '__main__':
    main()
