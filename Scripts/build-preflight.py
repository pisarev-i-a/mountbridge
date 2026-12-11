#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build ntfs-preflight and ntfs-fixture against MountBridge's hermetic static libntfs-3g.a.

Delegates full static library + ntfsprogs compilation to Scripts/build-ntfs-tools.py
when .build/ntfs-tools/ artifacts are missing (or --rebuild is requested). When
.build/ntfs-tools/lib/libntfs-3g.a and headers already match the requested architecture,
recompiles ntfs-preflight, ntfs-fixture, and ntfs-undo directly against them.
Compiles only; never opens a disk.
"""
from __future__ import annotations

import argparse
import os
import pathlib
import platform
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
OUT = ROOT / '.build/ntfs-tools'
COMPAT_BIN = ROOT / '.build/ntfs-replay/bin'
LIB = OUT / 'lib/libntfs-3g.a'
INCLUDE = OUT / 'include'
REQUIRED_SIBLINGS = ('ntfs-replay', 'ntfs-undo', 'ntfs-undo-test', 'mkntfs', 'ntfscp')


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        '--arch',
        choices=('host', 'universal'),
        default='host',
        help='Target architecture slice(s): host (default) or universal.',
    )
    parser.add_argument(
        '--min-macos',
        default='14.0',
        help='Minimum macOS deployment target (default: 14.0).',
    )
    parser.add_argument(
        '--sign-identity',
        default='-',
        help='Codesign identity ("-" for ad-hoc, or Developer ID).',
    )
    parser.add_argument(
        '--rebuild',
        action='store_true',
        help='Always rebuild libntfs-3g.a and all NTFS tools from the source tarball.',
    )
    return parser.parse_args()


def run(*args) -> None:
    subprocess.run([str(a) for a in args], check=True, cwd=ROOT)


def codesign_binary(path: pathlib.Path, identity: str) -> None:
    cmd = ['/usr/bin/codesign', '--force', '--sign', identity]
    if identity != '-':
        cmd.extend(['--options', 'runtime', '--timestamp'])
    cmd.append(str(path))
    run(*cmd)
    run('/usr/bin/codesign', '--verify', '--strict', path)


def archive_arches(path: pathlib.Path) -> set[str]:
    if not path.is_file():
        return set()
    res = subprocess.run(['/usr/bin/lipo', '-archs', str(path)], capture_output=True, text=True)
    if res.returncode != 0:
        return set()
    return set(res.stdout.split())


def fast_rebuild_ready(expected_arches: set[str]) -> bool:
    if not LIB.is_file() or not (INCLUDE / 'config.h').is_file() or not (INCLUDE / 'ntfs-3g/volume.h').is_file():
        return False
    if archive_arches(LIB) != expected_arches:
        return False
    return all((OUT / 'bin' / name).is_file() for name in REQUIRED_SIBLINGS)


def compile_static_tool(
    source: pathlib.Path,
    output: pathlib.Path,
    arches: list[str],
    min_macos: str,
    link_libntfs: bool,
    identity: str,
) -> None:
    stage = ROOT / '.build/preflight-stage'
    stage.mkdir(parents=True, exist_ok=True)
    slices: list[pathlib.Path] = []
    try:
        for arch in arches:
            target = output if len(arches) == 1 else stage / f'{output.name}.{arch}'
            cmd = [
                '/usr/bin/clang',
                '-arch', arch,
                f'-mmacosx-version-min={min_macos}',
                '-Wl,-S',
                '-O2',
                '-Wall',
                '-Wextra',
                '-Werror',
                '-D_FILE_OFFSET_BITS=64',
            ]
            if link_libntfs:
                cmd.extend([
                    '-DHAVE_CONFIG_H',
                    '-I', str(INCLUDE),
                    '-I', str(INCLUDE / 'ntfs-3g'),
                    str(source),
                    str(LIB),
                    '-framework', 'CoreFoundation',
                ])
            else:
                cmd.append(str(source))
            cmd.extend(['-o', str(target)])
            run(*cmd)
            slices.append(target)
        if len(slices) > 1:
            run('/usr/bin/lipo', '-create', *slices, '-output', output)
        output.chmod(0o755)
        codesign_binary(output, identity)
    finally:
        if stage.exists():
            shutil.rmtree(stage)


def main() -> int:
    args = parse_args()
    host_arch = platform.machine()
    arches = [host_arch] if args.arch == 'host' else ['arm64', 'x86_64']

    if args.rebuild or not fast_rebuild_ready(set(arches)):
        run(
            sys.executable,
            ROOT / 'Scripts/build-ntfs-tools.py',
            '--arch', args.arch,
            '--min-macos', args.min_macos,
            '--sign-identity', args.sign_identity,
        )
    else:
        out_bin = OUT / 'bin'
        out_bin.mkdir(parents=True, exist_ok=True)
        compile_static_tool(
            ROOT / 'Sources/NTFSPreflight.c',
            out_bin / 'ntfs-preflight',
            arches,
            args.min_macos,
            link_libntfs=True,
            identity=args.sign_identity,
        )
        compile_static_tool(
            ROOT / 'Tests/NTFSFixture.c',
            out_bin / 'ntfs-fixture',
            arches,
            args.min_macos,
            link_libntfs=True,
            identity=args.sign_identity,
        )
        compile_static_tool(
            ROOT / 'Sources/NTFSUndo.c',
            out_bin / 'ntfs-undo',
            arches,
            args.min_macos,
            link_libntfs=False,
            identity=args.sign_identity,
        )
        COMPAT_BIN.mkdir(parents=True, exist_ok=True)
        for name in ('ntfs-preflight', 'ntfs-fixture', 'ntfs-undo'):
            shutil.copy2(out_bin / name, COMPAT_BIN / name)

    print(OUT / 'bin/ntfs-preflight')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
