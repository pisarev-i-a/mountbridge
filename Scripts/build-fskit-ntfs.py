#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build MountBridge's native Apple FSKit Read-Write NTFS module (MountBridgeNTFS.appex)
and standalone end-to-end test binary (fskit-ntfs-tests) powered by static libntfs-3g.a.

Pure GPL-3.0-or-later: zero FUSE-T, zero macFUSE, zero libintl, zero external dylibs.
Compiles only; never installs an extension and never opens any user disk.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import platform
import plistlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = ROOT / 'Sources/FSKitNTFS'
TESTS = ROOT / 'Tests/FSKitNTFS'
NTFS_TOOLS = ROOT / '.build/ntfs-tools'
OUT = ROOT / '.build/fskit'


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        '--arch',
        choices=('host', 'universal'),
        default='host',
        help='Target architecture slice(s): host (default) or universal (arm64 + x86_64).',
    )
    parser.add_argument(
        '--min-macos',
        default='15.4',
        help='Minimum macOS deployment target for FSKit extension (default: 15.4).',
    )
    parser.add_argument(
        '--bundle-id-prefix',
        default='io.github.mountbridge',
        help='Bundle ID prefix (default: io.github.mountbridge -> io.github.mountbridge.fskit.ntfs).',
    )
    parser.add_argument(
        '--sign-identity',
        default='-',
        help='Codesign identity ("-" for ad-hoc, or Developer ID).',
    )
    return parser.parse_args()


def run(*args, cwd: pathlib.Path = ROOT) -> None:
    cmd = [str(a) for a in args]
    subprocess.run(cmd, cwd=cwd, check=True)


def lib_has_arches(lib_path: pathlib.Path, required_arches: list[str]) -> bool:
    if not lib_path.is_file():
        return False
    proc = subprocess.run(['/usr/bin/lipo', '-archs', str(lib_path)], capture_output=True, text=True)
    if proc.returncode != 0:
        return False
    present = set(proc.stdout.strip().split())
    return all(a in present for a in required_arches)


def ensure_ntfs_tools(arch_mode: str, required_arches: list[str], sign_identity: str) -> tuple[pathlib.Path, pathlib.Path]:
    lib = NTFS_TOOLS / 'lib/libntfs-3g.a'
    inc = NTFS_TOOLS / 'include'
    need_build = (
        not lib_has_arches(lib, required_arches)
        or not (inc / 'config.h').is_file()
        or not (inc / 'ntfs-3g/volume.h').is_file()
    )
    if need_build:
        run(
            sys.executable,
            ROOT / 'Scripts/build-ntfs-tools.py',
            '--arch', arch_mode,
            '--sign-identity', sign_identity,
        )
    if not lib_has_arches(lib, required_arches):
        raise SystemExit(f'static libntfs-3g.a missing required arch(es) {required_arches}: {lib}')
    if not (inc / 'config.h').is_file() or not (inc / 'ntfs-3g/volume.h').is_file():
        raise SystemExit(f'missing ntfs-3g headers under {inc}')
    return lib, inc


def verify_clean_linkage(binary: pathlib.Path) -> list[str]:
    output = subprocess.check_output(['/usr/bin/otool', '-L', str(binary)], text=True)
    deps: list[str] = []
    forbidden = ('macfuse', 'libfuse', 'fuse-t', 'libintl', 'libntfs')
    for line in output.splitlines():
        stripped = line.strip()
        if not stripped or stripped.endswith(':'):
            continue
        dep = stripped.split(' (', 1)[0]
        if not dep:
            continue
        if dep not in deps:
            deps.append(dep)
        low = dep.lower()
        if any(bad in low for bad in forbidden):
            raise SystemExit(f'forbidden dynamic dependency in {binary}: {dep}')
        if not (dep.startswith('/System/Library/') or dep.startswith('/usr/lib/')):
            raise SystemExit(f'non-system dynamic dependency in {binary}: {dep}')
    return deps


def codesign_target(path: pathlib.Path, identity: str, entitlements: pathlib.Path | None = None) -> None:
    cmd = ['/usr/bin/codesign', '--force', '--sign', identity]
    if identity != '-':
        cmd.extend(['--options', 'runtime', '--timestamp'])
        if entitlements is not None:
            cmd.extend(['--entitlements', str(entitlements)])
    cmd.append(str(path))
    run(*cmd)
    run('/usr/bin/codesign', '--verify', '--strict', path)


def build_slice(
    arch: str,
    min_macos: str,
    lib_path: pathlib.Path,
    inc_dir: pathlib.Path,
    slice_dir: pathlib.Path,
) -> tuple[pathlib.Path, pathlib.Path]:
    slice_dir.mkdir(parents=True, exist_ok=True)
    c_flags = [
        '-arch', arch,
        f'-mmacosx-version-min={min_macos}',
        '-O2',
        '-Wall',
        '-Wextra',
        '-Werror',
        '-D_FILE_OFFSET_BITS=64',
        '-DHAVE_CONFIG_H',
        '-I', inc_dir,
        '-I', inc_dir / 'ntfs-3g',
        '-I', SRC,
    ]
    block_io_o = slice_dir / 'FSKitBlockIO.o'
    engine_o = slice_dir / 'NTFS3GVolumeEngine.o'
    objc_o = slice_dir / 'FSKitNTFS.o'

    run('/usr/bin/clang', *c_flags, '-c', SRC / 'FSKitBlockIO.c', '-o', block_io_o)
    run('/usr/bin/clang', *c_flags, '-c', SRC / 'NTFS3GVolumeEngine.c', '-o', engine_o)
    run(
        '/usr/bin/clang',
        '-arch', arch,
        f'-mmacosx-version-min={min_macos}',
        '-fobjc-arc',
        '-fmodules',
        '-O2',
        '-Wall',
        '-Wextra',
        '-Werror',
        '-I', SRC,
        '-c', SRC / 'FSKitNTFS.m',
        '-o', objc_o,
    )

    appex_bin = slice_dir / 'MountBridgeNTFS'
    run(
        '/usr/bin/swiftc',
        '-warnings-as-errors',
        '-parse-as-library',
        '-O',
        '-target', f'{arch}-apple-macosx{min_macos}',
        '-import-objc-header', SRC / 'FSKitNTFS.h',
        SRC / 'Extension.swift',
        objc_o,
        engine_o,
        block_io_o,
        lib_path,
        '-framework', 'FSKit',
        '-framework', 'CoreFoundation',
        '-o', appex_bin,
    )

    test_bin = slice_dir / 'fskit-ntfs-tests'
    run(
        '/usr/bin/clang',
        '-arch', arch,
        f'-mmacosx-version-min={min_macos}',
        '-O2',
        '-Wall',
        '-Wextra',
        '-Werror',
        '-D_FILE_OFFSET_BITS=64',
        '-I', SRC,
        TESTS / 'FSKitNTFSTests.c',
        engine_o,
        block_io_o,
        lib_path,
        '-framework', 'CoreFoundation',
        '-o', test_bin,
    )
    return appex_bin, test_bin


def main() -> int:
    args = parse_args()
    host_arch = platform.machine()
    if host_arch not in ('arm64', 'x86_64'):
        raise SystemExit(f'unsupported host architecture: {host_arch}')
    arches = [host_arch] if args.arch == 'host' else ['arm64', 'x86_64']

    lib_path, inc_dir = ensure_ntfs_tools(args.arch, arches, args.sign_identity)

    OUT.mkdir(parents=True, exist_ok=True)
    report_path = OUT / 'build-report.json'
    report_path.unlink(missing_ok=True)

    slices_root = OUT / 'slices'
    if slices_root.exists():
        shutil.rmtree(slices_root)

    slice_outputs: list[tuple[pathlib.Path, pathlib.Path]] = []
    for arch in arches:
        slice_outputs.append(build_slice(arch, args.min_macos, lib_path, inc_dir, slices_root / arch))

    appex = OUT / 'MountBridgeNTFS.appex'
    if appex.exists():
        shutil.rmtree(appex)
    appex_bin = appex / 'Contents/MacOS/MountBridgeNTFS'
    appex_bin.parent.mkdir(parents=True, exist_ok=True)
    test_bin = OUT / 'fskit-ntfs-tests'

    if len(arches) == 1:
        shutil.copy2(slice_outputs[0][0], appex_bin)
        shutil.copy2(slice_outputs[0][1], test_bin)
    else:
        run('/usr/bin/lipo', '-create', *(s[0] for s in slice_outputs), '-output', appex_bin)
        run('/usr/bin/lipo', '-create', *(s[1] for s in slice_outputs), '-output', test_bin)

    appex_bin.chmod(0o755)
    test_bin.chmod(0o755)

    prefix = args.bundle_id_prefix.rstrip('.')
    if not prefix:
        raise SystemExit('--bundle-id-prefix cannot be empty')
    bundle_id = f'{prefix}.fskit.ntfs'
    info_plist = {
        'CFBundleExecutable': appex_bin.name,
        'CFBundleIdentifier': bundle_id,
        'CFBundleName': 'MountBridge NTFS',
        'CFBundlePackageType': 'XPC!',
        'CFBundleShortVersionString': '1.0.0',
        'CFBundleVersion': '1',
        'LSMinimumSystemVersion': args.min_macos,
        'NSHumanReadableCopyright': 'Copyright © 2026 MountBridge Contributors. Licensed under GPL-3.0-or-later.',
        'EXAppExtensionAttributes': {
            'EXExtensionPointIdentifier': 'com.apple.fskit.fsmodule',
            'FSShortName': 'mbntfs',
            'FSSupportsBlockResources': True,
            'FSSupportsGenericURLResources': False,
            'FSSupportsPathURLs': False,
            'FSMediaTypes': {},
            'FSPersonalities': {
                'NTFS': {
                    'FSName': 'MountBridge NTFS',
                },
            },
        },
    }
    (appex / 'Contents/Info.plist').write_bytes(plistlib.dumps(info_plist))

    res_dir = appex / 'Contents/Resources'
    res_dir.mkdir(exist_ok=True)
    if (ROOT / 'LICENSE').is_file():
        shutil.copy2(ROOT / 'LICENSE', res_dir / 'LICENSE')
    if (ROOT / 'THIRD_PARTY_NOTICES.md').is_file():
        shutil.copy2(ROOT / 'THIRD_PARTY_NOTICES.md', res_dir / 'THIRD_PARTY_NOTICES.md')
    licenses_dir = NTFS_TOOLS / 'licenses'
    if licenses_dir.is_dir():
        for lic in sorted(licenses_dir.iterdir()):
            if lic.is_file():
                shutil.copy2(lic, res_dir / lic.name)

    entitlements_path = OUT / 'FSKit.entitlements.plist'
    entitlements = {
        'com.apple.developer.fskit.fsmodule': True,
        'com.apple.security.app-sandbox': True,
    }
    entitlements_path.write_bytes(plistlib.dumps(entitlements))

    # Verify hermetic linkage BEFORE and AFTER codesigning.
    appex_deps = verify_clean_linkage(appex_bin)
    test_deps = verify_clean_linkage(test_bin)

    codesign_target(test_bin, args.sign_identity)
    codesign_target(appex, args.sign_identity, entitlements=entitlements_path if args.sign_identity != '-' else None)

    report = {
        'module': 'MountBridgeNTFS.appex',
        'bundle_id': bundle_id,
        'short_name': 'mbntfs',
        'arches': arches,
        'min_macos': args.min_macos,
        'license': 'GPL-3.0-or-later',
        'write_supported': True,
        'static_libntfs3g': True,
        'macfuse_dependency': False,
        'fuse_t_dependency': False,
        'libintl_dependency': False,
        'signing': 'ad-hoc' if args.sign_identity == '-' else args.sign_identity,
        'extension': str(appex.relative_to(ROOT)),
        'entitlements_template': str(entitlements_path.relative_to(ROOT)),
        'tests_binary': str(test_bin.relative_to(ROOT)),
        'appex_dylibs': appex_deps,
        'test_dylibs': test_deps,
    }
    report_path.write_text(json.dumps(report, indent=2) + '\n', encoding='utf-8')
    print(OUT)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
