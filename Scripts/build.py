#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Self-sufficient Universal 2 build and release pipeline for MountBridge.

Builds MountBridge.app, its privileged helper bundle (MountBridge NTFS.app),
static NTFS-3G C utilities (via Scripts/build-ntfs-tools.py), user-space write
cache (libmbcache.dylib) & anti-hang watchdog (mb-guard), and the pure-GPLv3+
native Apple FSKit Read-Write NTFS extension (MountBridgeNTFS.appex) using Apple
Command Line Tools only.

Zero dependencies on /Library/PrivilegedHelperTools, backup directories,
Homebrew, full Xcode, macFUSE.pkg, libintl, or third-party proprietary binaries.
Never installs system files and never accesses physical user disks.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import platform
import plistlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
BUILD = ROOT / '.build'
APP = BUILD / 'MountBridge.app'
NTFS_TOOLS = BUILD / 'ntfs-tools'
FSKIT_OUT = BUILD / 'fskit'
MBCACHE_OUT = BUILD / 'mbcache'
RELEASE_DIR = BUILD / 'release'

MACHO_MAGICS = {
    b'\xcf\xfa\xed\xfe',  # MH_MAGIC_64
    b'\xfe\xed\xfa\xcf',  # MH_CIGAM_64
    b'\xce\xfa\xed\xfe',  # MH_MAGIC
    b'\xfe\xed\xfa\xce',  # MH_CIGAM
    b'\xca\xfe\xba\xbe',  # FAT_MAGIC
    b'\xbe\xba\xfe\xca',  # FAT_CIGAM
    b'\xca\xfe\xba\xbf',  # FAT_MAGIC_64
    b'\xbf\xba\xfe\xca',  # FAT_CIGAM_64
}

CORE_SWIFT = [
    ROOT / 'Sources/Localization.swift',
    ROOT / 'Sources/Core.swift',
    ROOT / 'Sources/Ejection.swift',
    ROOT / 'Sources/NTFS.swift',
    ROOT / 'Sources/Recovery.swift',
    ROOT / 'Sources/Maintenance.swift',
    ROOT / 'Sources/Rescue.swift',
    ROOT / 'Sources/Format.swift',
]

APP_SWIFT = [
    *CORE_SWIFT,
    ROOT / 'Sources/NTFSHandoff.swift',
    ROOT / 'Sources/BlockerRelease.swift',
    ROOT / 'Sources/OnboardingUI.swift',
    ROOT / 'Sources/SettingsUI.swift',
    ROOT / 'Sources/HelpUI.swift',
    ROOT / 'Sources/App.swift',
    ROOT / 'Sources/MaintenanceUI.swift',
    ROOT / 'Sources/FormatUI.swift',
]

HELPER_SWIFT = [
    *CORE_SWIFT,
    ROOT / 'Sources/NTFSBackend.swift',
    ROOT / 'Sources/NTFSMount.swift',
    ROOT / 'Sources/Helper.swift',
]

BUNDLED_NTFS_TOOLS = (
    'ntfs-preflight',
    'ntfs-replay',
    'ntfs-undo',
    'mkntfs',
)

NTFS_LICENSE_FILES = (
    'NTFS-COPYING',
    'NTFS-COPYING.LIB',
    'NTFS-AUTHORS',
)

FORBIDDEN_OSS_SUBSTRINGS = (
    'macfuse.pkg',
    'go-nfsv4',
    'libfuse-t',
    'libintl',
    'ntfs-3g-nfs.bin',
    'fuse-t-license',
)

FORBIDDEN_DYLIB_SUBSTRINGS = (
    'macfuse',
    'libfuse',
    'fuse-t',
    'libintl',
)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        '--arch',
        choices=('host', 'universal'),
        default='host',
        help='Build target architecture: host (default) or universal (arm64 + x86_64 via lipo).',
    )
    parser.add_argument(
        '--min-macos',
        default='14.0',
        help='Minimum macOS deployment target for MountBridge.app and tools (default: 14.0; FSKit uses >= 15.4).',
    )
    parser.add_argument(
        '--bundle-id-prefix',
        default='io.github.mountbridge',
        help='Reverse-DNS bundle identifier prefix (default: io.github.mountbridge).',
    )
    parser.add_argument(
        '--version',
        default='1.1.1',
        help='Unified marketing version (CFBundleShortVersionString) for app, helper, and extension (default: 1.1.1).',
    )
    parser.add_argument(
        '--build-number',
        default='13',
        help='Unified build number (CFBundleVersion) for app, helper, and extension (default: 13).',
    )
    parser.add_argument(
        '--sign-identity',
        default='-',
        help='Codesign identity ("-" for ad-hoc, or "Developer ID Application: ..." for hardened runtime + timestamp).',
    )
    parser.add_argument(
        '--notarize-profile',
        default=None,
        help='Optional notarytool keychain profile; submits and staples both MountBridge.app and the built DMG (requires --dmg and Developer ID).',
    )
    parser.add_argument(
        '--fskit-profile',
        default=None,
        help='Optional Developer ID provisioning profile (.provisionprofile) to embed into MountBridgeNTFS.appex/Contents/embedded.provisionprofile.',
    )

    fskit_group = parser.add_mutually_exclusive_group()
    fskit_group.add_argument(
        '--with-fskit',
        action='store_const',
        const=True,
        dest='with_fskit',
        help='Build and embed pure-GPLv3+ MountBridgeNTFS.appex FSKit module (default: enabled).',
    )
    fskit_group.add_argument(
        '--no-fskit',
        action='store_const',
        const=False,
        dest='with_fskit',
        help='Skip building and embedding MountBridgeNTFS.appex.',
    )
    parser.set_defaults(with_fskit=None)

    parser.add_argument(
        '--bundle-local-fuset',
        action='store_true',
        help='OPT-IN ONLY for private non-commercial builds: build a local NTFS-3G driver using the FUSE-T 1.2.7 SDK (default: OFF).',
    )
    parser.add_argument(
        '--fuset-sdk', type=pathlib.Path, default=None,
        help='FUSE-T 1.2.7 SDK root (include, lib, bin and LICENSE.rtf). Requires --bundle-local-fuset.',
    )
    parser.add_argument(
        '--dmg',
        action='store_true',
        help='Create a compressed release DMG under .build/release/ with Applications symlink and SHA256SUMS.txt.',
    )
    parser.add_argument(
        '--skip-tests',
        action='store_true',
        help='Skip running Swift, C, and FSKit test suites (fast build mode).',
    )
    return parser.parse_args()


def run(*args, cwd: pathlib.Path = ROOT) -> None:
    cmd = [str(a) for a in args]
    subprocess.run(cmd, cwd=cwd, check=True)


def version_tuple(ver: str) -> tuple[int, ...]:
    parts: list[int] = []
    for item in ver.split('.'):
        try:
            parts.append(int(item))
        except ValueError:
            raise SystemExit(f'invalid macOS version string: {ver!r}')
    if not parts:
        raise SystemExit(f'invalid macOS version string: {ver!r}')
    return tuple(parts)


def resolve_fskit_min_macos(min_macos: str) -> str:
    return min_macos if version_tuple(min_macos) >= (15, 4) else '15.4'


def sdk_has_fskit() -> bool:
    proc = subprocess.run(['/usr/bin/xcrun', '--show-sdk-path'], capture_output=True, text=True)
    if proc.returncode != 0:
        return False
    sdk = pathlib.Path(proc.stdout.strip())
    return (sdk / 'System/Library/Frameworks/FSKit.framework').is_dir()


def is_macho_file(path: pathlib.Path) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    try:
        with path.open('rb') as handle:
            magic = handle.read(4)
    except OSError:
        return False
    return magic in MACHO_MAGICS


def macho_arches(path: pathlib.Path) -> set[str]:
    if not path.is_file():
        return set()
    proc = subprocess.run(['/usr/bin/lipo', '-archs', str(path)], capture_output=True, text=True)
    if proc.returncode != 0:
        return set()
    return set(proc.stdout.strip().split())


def verify_macho_arches(path: pathlib.Path, expected_arches: list[str]) -> None:
    actual = macho_arches(path)
    expected = set(expected_arches)
    if actual != expected:
        raise SystemExit(f'architecture mismatch in {path}: got {sorted(actual)}, expected {sorted(expected)}')


def verify_clean_linkage(path: pathlib.Path, allowed_self_ids: set[str] | None = None) -> None:
    output = subprocess.check_output(['/usr/bin/otool', '-L', str(path)], text=True)
    allowed_ids = allowed_self_ids or set()
    for line in output.splitlines():
        if not line.startswith(('\t', ' ')):
            continue
        dep = line.strip().split(' (', 1)[0]
        if not dep or dep in allowed_ids:
            continue
        low = dep.lower()
        for bad in FORBIDDEN_DYLIB_SUBSTRINGS:
            if bad in low:
                raise SystemExit(f'forbidden dynamic dependency in {path}: {dep}')
        if not (dep.startswith('/System/Library/') or dep.startswith('/usr/lib/')):
            raise SystemExit(f'non-system dynamic library dependency in {path}: {dep}')


def codesign_target(
    path: pathlib.Path,
    identity: str,
    *,
    entitlements: pathlib.Path | None = None,
    deep_verify: bool = False,
) -> None:
    cmd = ['/usr/bin/codesign', '--force', '--sign', identity]
    if identity != '-':
        cmd.extend(['--options', 'runtime', '--timestamp'])
        if entitlements is not None:
            cmd.extend(['--entitlements', str(entitlements)])
    cmd.append(str(path))
    run(*cmd)
    verify_cmd = ['/usr/bin/codesign', '--verify', '--strict']
    if deep_verify:
        verify_cmd.insert(2, '--deep')
    verify_cmd.append(str(path))
    run(*verify_cmd)


def compile_universal_swift(
    sources: list[pathlib.Path],
    output: pathlib.Path,
    arches: list[str],
    min_macos: str,
    frameworks: list[str],
    stage_dir: pathlib.Path,
) -> None:
    for src in sources:
        if not src.is_file():
            raise SystemExit(f'missing Swift source file: {src}')
    stage_dir.mkdir(parents=True, exist_ok=True)
    slices: list[pathlib.Path] = []
    fw_flags: list[str] = []
    for fw in frameworks:
        fw_flags.extend(['-framework', fw])

    for arch in arches:
        slice_out = output if len(arches) == 1 else stage_dir / f'{output.name}.{arch}'
        run(
            '/usr/bin/swiftc',
            '-O', '-j', '4',
            '-warnings-as-errors',
            '-parse-as-library',
            '-target', f'{arch}-apple-macosx{min_macos}',
            *sources,
            *fw_flags,
            '-o', slice_out,
        )
        slices.append(slice_out)

    if len(slices) > 1:
        run('/usr/bin/lipo', '-create', *slices, '-output', output)
    output.chmod(0o755)


def compile_universal_c(
    source: pathlib.Path,
    output: pathlib.Path,
    arches: list[str],
    min_macos: str,
    extra_flags: list[str],
    stage_dir: pathlib.Path,
) -> None:
    if not source.is_file():
        raise SystemExit(f'missing C source file: {source}')
    stage_dir.mkdir(parents=True, exist_ok=True)
    slices: list[pathlib.Path] = []
    for arch in arches:
        slice_out = output if len(arches) == 1 else stage_dir / f'{output.name}.{arch}'
        run(
            '/usr/bin/clang',
            '-arch', arch,
            f'-mmacosx-version-min={min_macos}',
            '-O2',
            '-Wall',
            '-Wextra',
            '-Werror',
            *extra_flags,
            source,
            '-o', slice_out,
        )
        slices.append(slice_out)

    if len(slices) > 1:
        run('/usr/bin/lipo', '-create', *slices, '-output', output)
    output.chmod(0o755)


def ensure_ntfs_tools(arch_mode: str, expected_arches: list[str], min_macos: str, sign_identity: str) -> None:
    expected_set = set(expected_arches)
    tools_ready = (
        (NTFS_TOOLS / 'lib/libntfs-3g.a').is_file()
        and macho_arches(NTFS_TOOLS / 'lib/libntfs-3g.a') == expected_set
        and all((NTFS_TOOLS / 'bin' / name).is_file() and macho_arches(NTFS_TOOLS / 'bin' / name) == expected_set for name in BUNDLED_NTFS_TOOLS)
        and all((NTFS_TOOLS / 'licenses' / lic).is_file() for lic in NTFS_LICENSE_FILES)
    )
    if sign_identity != '-' or not tools_ready:
        run(
            sys.executable,
            ROOT / 'Scripts/build-ntfs-tools.py',
            '--arch', arch_mode,
            '--min-macos', min_macos,
            '--sign-identity', sign_identity,
        )
    else:
        run(
            sys.executable,
            ROOT / 'Scripts/build-preflight.py',
            '--arch', arch_mode,
            '--min-macos', min_macos,
            '--sign-identity', sign_identity,
        )


def build_private_driver(sdk: pathlib.Path, payload: pathlib.Path, licenses: pathlib.Path,
                         arches: list[str], min_macos: str, stage: pathlib.Path) -> None:
    """Build a local driver from the same pinned sources as the preflight tools."""
    library = 'libfuse-t-1.2.7.dylib'
    for resource in ('bin/go-nfsv4', f'lib/{library}', 'include/fuse/fuse.h', 'LICENSE.rtf'):
        if not (sdk / resource).is_file():
            raise SystemExit(f'Missing FUSE-T 1.2.7 SDK component: {sdk / resource}')
    for resource in ('bin/go-nfsv4', f'lib/{library}'):
        if not set(arches).issubset(macho_arches(sdk / resource)):
            raise SystemExit(f'FUSE-T SDK lacks requested architectures: {resource}')
        shutil.copy2(sdk / resource, payload / resource)
        (payload / resource).chmod(0o755)
    shutil.copy2(sdk / 'LICENSE.rtf', licenses / 'FUSE-T-License.rtf')
    slices = []
    for arch in arches:
        source = BUILD / 'ntfs-src' / arch / 'src/ntfs-3g-2026.7.7'
        out = stage / f'ntfs-3g-nfs.{arch}'
        run('/usr/bin/clang', '-arch', arch, f'-mmacosx-version-min={min_macos}',
            '-O2', '-DHAVE_CONFIG_H', '-D_FILE_OFFSET_BITS=64', '-DFUSE_USE_VERSION=26',
            '-I', source, '-I', source / 'include', '-I', source / 'include/ntfs-3g',
            '-I', sdk / 'include/fuse', '-Wno-deprecated-declarations', '-Wl,-headerpad_max_install_names',
            source / 'src/ntfs-3g.c', source / 'src/ntfs-3g_common.c',
            NTFS_TOOLS / 'lib/libntfs-3g.a', payload / 'lib' / library,
            '-framework', 'CoreFoundation', '-liconv', '-licucore', '-o', out)
        slices.append(out)
    driver = payload / 'bin/ntfs-3g-nfs.bin'
    run('/usr/bin/lipo', '-create', *slices, '-output', driver)
    dependency = '@executable_path/../lib/' + library
    run('/usr/bin/install_name_tool', '-change', '@rpath/libfuse-t.dylib', dependency, driver)
    verify_macho_arches(driver, arches)
    for arch in arches:
        output = subprocess.check_output(['/usr/bin/otool', '-arch', arch, '-L', driver], text=True)
        deps = [line.strip().split(' (', 1)[0] for line in output.splitlines()[1:]]
        if dependency not in deps or any(d != dependency and not d.startswith(('/usr/lib/', '/System/Library/')) for d in deps):
            raise SystemExit(f'Unexpected NTFS driver dependencies ({arch}): {deps}')


def run_swift_unit_tests(host_arch: str, min_macos: str) -> None:
    swift_test_flags = [
        '/usr/bin/swiftc',
        '-warnings-as-errors',
        '-parse-as-library',
        '-target', f'{host_arch}-apple-macosx{min_macos}',
    ]
    fw_flags = ['-framework', 'Security', '-framework', 'ServiceManagement']

    for name in ('CoreTests', 'EjectionTests', 'RecoveryTests', 'MaintenanceTests', 'FormatTests'):
        test_bin = BUILD / name
        run(*swift_test_flags, *CORE_SWIFT, ROOT / f'Tests/{name}.swift', *fw_flags, '-o', test_bin)
        run(test_bin)

    ntfs_test_bin = BUILD / 'NTFSTests'
    run(
        *swift_test_flags,
        *CORE_SWIFT,
        ROOT / 'Sources/NTFSHandoff.swift',
        ROOT / 'Sources/NTFSBackend.swift',
        ROOT / 'Sources/NTFSMount.swift',
        ROOT / 'Tests/NTFSTests.swift',
        *fw_flags,
        '-o', ntfs_test_bin,
    )
    run(ntfs_test_bin)


def audit_bundle(
    app_path: pathlib.Path,
    expected_arches: list[str],
    *,
    bundle_local_fuset: bool,
    fskit_embedded: bool,
) -> None:
    payload = app_path / 'Contents/Resources/NTFSPayload'

    # 1. Never allow symlinks or special files inside NTFSPayload (matches install-ntfs.sh security gate).
    for item in payload.rglob('*'):
        if item.is_symlink():
            raise SystemExit(f'security audit failed: symlink found in NTFSPayload: {item}')
        if not (item.is_file() or item.is_dir()):
            raise SystemExit(f'security audit failed: special file found in NTFSPayload: {item}')

    # 2. Enforce OSS purity when --bundle-local-fuset is NOT enabled.
    if not bundle_local_fuset:
        for item in app_path.rglob('*'):
            low = item.name.lower()
            for forbidden in FORBIDDEN_OSS_SUBSTRINGS:
                if forbidden in low:
                    raise SystemExit(f'OSS purity audit failed: forbidden file in app bundle: {item}')

    # 3. Verify architecture slices and system-only dynamic linkage on every MountBridge-built Mach-O.
    built_machos: list[tuple[pathlib.Path, set[str]]] = [
        (app_path / 'Contents/MacOS/MountBridge', set()),
        (app_path / 'Contents/MacOS/mb-installer', set()),
        (payload / 'MountBridgeHelper', set()),
        (payload / 'MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper', set()),
        (payload / 'lib/libmbcache.dylib', {'@executable_path/../lib/libmbcache.dylib'}),
        (payload / 'bin/mb-foreground', set()),
        (payload / 'bin/mb-guard', set()),
    ]
    if not bundle_local_fuset:
        built_machos.append((payload / 'bin/mb-nfs', set()))
    for tool in BUNDLED_NTFS_TOOLS:
        built_machos.append((payload / 'bin' / tool, set()))
    if fskit_embedded:
        built_machos.append((app_path / 'Contents/Extensions/MountBridgeNTFS.appex/Contents/MacOS/MountBridgeNTFS', set()))

    for macho, allowed_ids in built_machos:
        if not is_macho_file(macho):
            raise SystemExit(f'expected Mach-O binary missing: {macho}')
        verify_macho_arches(macho, expected_arches)
        verify_clean_linkage(macho, allowed_self_ids=allowed_ids)


def sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def build_dmg(
    app_path: pathlib.Path,
    version: str,
    arch_label: str,
    sign_identity: str,
    notarize_profile: str | None,
) -> pathlib.Path:
    RELEASE_DIR.mkdir(parents=True, exist_ok=True)
    if notarize_profile:
        app_zip = BUILD / f'MountBridge-{version}-notarize.zip'
        if app_zip.exists():
            app_zip.unlink()
        try:
            run('/usr/bin/ditto', '-c', '-k', '--keepParent', app_path, app_zip)
            run(
                '/usr/bin/xcrun',
                'notarytool',
                'submit',
                app_zip,
                '--keychain-profile', notarize_profile,
                '--wait',
            )
            run('/usr/bin/xcrun', 'stapler', 'staple', app_path)
            run('/usr/bin/xcrun', 'stapler', 'validate', app_path)
        finally:
            if app_zip.exists():
                app_zip.unlink()

    dmg_name = f'MountBridge-{version}-macOS-{arch_label}.dmg'
    dmg_path = RELEASE_DIR / dmg_name
    stage = BUILD / 'dmg-stage'
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)
    try:
        run('/usr/bin/ditto', app_path, stage / 'MountBridge.app')
        os.symlink('/Applications', stage / 'Applications')
        if dmg_path.exists():
            dmg_path.unlink()
        run(
            '/usr/bin/hdiutil',
            'create',
            '-volname', f'MountBridge {version}',
            '-srcfolder', stage,
            '-ov',
            '-format', 'UDZO',
            '-imagekey', 'zlib-level=9',
            dmg_path,
        )
    finally:
        if stage.exists():
            shutil.rmtree(stage)

    if sign_identity != '-':
        run('/usr/bin/codesign', '--force', '--sign', sign_identity, '--timestamp', dmg_path)
        run('/usr/bin/codesign', '--verify', '--verbose=2', dmg_path)

    if notarize_profile:
        run(
            '/usr/bin/xcrun',
            'notarytool',
            'submit',
            dmg_path,
            '--keychain-profile', notarize_profile,
            '--wait',
        )
        run('/usr/bin/xcrun', 'stapler', 'staple', dmg_path)
        run('/usr/bin/xcrun', 'stapler', 'validate', dmg_path)

    checksum = sha256_file(dmg_path)
    sums_path = RELEASE_DIR / 'SHA256SUMS.txt'
    sums_path.write_text(f'{checksum}  {dmg_name}\n', encoding='utf-8')
    print(f'DMG: {dmg_path}')
    print(f'SHA256: {checksum}  {dmg_name}')
    return dmg_path


def main() -> int:
    args = parse_args()

    host_arch = platform.machine()
    if host_arch not in ('arm64', 'x86_64'):
        raise SystemExit(f'unsupported macOS architecture: {host_arch}')
    arches = [host_arch] if args.arch == 'host' else ['arm64', 'x86_64']
    arch_label = 'universal' if args.arch == 'universal' else host_arch
    prefix = args.bundle_id_prefix.rstrip('.')
    if not prefix:
        raise SystemExit('--bundle-id-prefix cannot be empty')

    if args.notarize_profile:
        if not args.dmg:
            raise SystemExit('--notarize-profile requires --dmg')
        if args.sign_identity == '-':
            raise SystemExit('--notarize-profile requires a Developer ID --sign-identity (not ad-hoc "-")')

    fskit_min_macos = resolve_fskit_min_macos(args.min_macos)
    want_fskit = True if args.with_fskit is None else args.with_fskit
    if want_fskit and not sdk_has_fskit():
        if args.with_fskit is True:
            raise SystemExit('FSKit.framework is not available in the active macOS SDK; install macOS 15.4+ SDK or pass --no-fskit.')
        print('WARNING: FSKit.framework not found in active SDK; skipping MountBridgeNTFS.appex.', file=sys.stderr)
        want_fskit = False

    if args.fuset_sdk and not args.bundle_local_fuset:
        raise SystemExit('--fuset-sdk requires --bundle-local-fuset')
    if args.bundle_local_fuset:
        if args.sign_identity != '-':
            raise SystemExit('The private FUSE-T cache requires an ad-hoc build. Hardened runtime is unsupported.')
        print(
            'WARNING: --bundle-local-fuset enabled. Resulting bundle includes third-party FUSE-T binaries '
            'for private non-commercial builds only.',
            file=sys.stderr,
        )

    BUILD.mkdir(parents=True, exist_ok=True)
    stage_root = BUILD / 'build-slices'
    if stage_root.exists():
        shutil.rmtree(stage_root)
    stage_root.mkdir(parents=True)

    # 1. Build static libntfs-3g.a and NTFS C utilities (hermetic Apple-CLT-only build).
    if args.bundle_local_fuset:
        # Re-extract the verified archive for each architecture rather than using stale objects.
        run(sys.executable, ROOT / 'Scripts/build-ntfs-tools.py', '--arch', args.arch, '--min-macos', args.min_macos)
    else:
        ensure_ntfs_tools(args.arch, arches, args.min_macos, args.sign_identity)

    # 2. Run Swift core & NTFS unit tests early unless --skip-tests is set.
    if not args.skip_tests:
        run_swift_unit_tests(host_arch, args.min_macos)

    # 3. Prepare clean MountBridge.app bundle directory layout.
    if APP.exists():
        shutil.rmtree(APP)
    contents = APP / 'Contents'
    macos = contents / 'MacOS'
    resources = contents / 'Resources'
    licenses_dir = resources / 'Licenses'
    launch_daemons = contents / 'Library/LaunchDaemons'
    payload = resources / 'NTFSPayload'
    payload_bin = payload / 'bin'
    payload_lib = payload / 'lib'

    for directory in (macos, resources, licenses_dir, launch_daemons, payload_bin, payload_lib):
        directory.mkdir(parents=True, exist_ok=True)

    # 4. Compile MountBridge main GUI application (Swift, host or Universal 2).
    compile_universal_swift(
        APP_SWIFT,
        macos / 'MountBridge',
        arches,
        args.min_macos,
        ['Security', 'ServiceManagement', 'UserNotifications'],
        stage_root / 'app',
    )

    # 5. Compile privileged NTFS helper (Swift, host or Universal 2).
    compile_universal_swift(
        HELPER_SWIFT,
        payload / 'MountBridgeHelper',
        arches,
        args.min_macos,
        ['Security', 'ServiceManagement'],
        stage_root / 'helper',
    )

    locale_dirs = sorted(
        p for p in (ROOT / 'Resources').iterdir()
        if p.is_dir() and p.name.endswith('.lproj') and (p / 'Localizable.strings').is_file()
    )
    locale_codes = [p.name[:-6] for p in locale_dirs]
    if 'en' not in locale_codes or 'ru' not in locale_codes:
        raise SystemExit('missing required en.lproj or ru.lproj localization directories')

    helper_app = payload / 'MountBridge NTFS.app'
    (helper_app / 'Contents/MacOS').mkdir(parents=True)
    (helper_app / 'Contents/Resources').mkdir(parents=True)
    shutil.copy2(payload / 'MountBridgeHelper', helper_app / 'Contents/MacOS/MountBridgeHelper')
    (helper_app / 'Contents/MacOS/MountBridgeHelper').chmod(0o755)
    shutil.copy2(ROOT / 'Resources/MountBridge.icns', helper_app / 'Contents/Resources/MountBridge.icns')
    for src_locale in locale_dirs:
        shutil.copytree(src_locale, helper_app / 'Contents/Resources' / src_locale.name)

    helper_info = {
        'CFBundleIdentifier': f'{prefix}.ntfs.helper',
        'CFBundleExecutable': 'MountBridgeHelper',
        'CFBundleName': 'MountBridge NTFS',
        'CFBundleDisplayName': 'MountBridge NTFS',
        'CFBundleIconFile': 'MountBridge',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': args.version,
        'CFBundleVersion': str(args.build_number),
        'CFBundleDevelopmentRegion': 'en',
        'CFBundleLocalizations': locale_codes,
        'LSUIElement': True,
        'LSMinimumSystemVersion': args.min_macos,
        'NSHumanReadableCopyright': 'Copyright © 2026 MountBridge Contributors. Licensed under GPL-3.0-or-later.',
        'NSRemovableVolumesUsageDescription': (
            'MountBridge NTFS helper mounts, checks, and formats selected external NTFS drives.'
        ),
    }
    (helper_app / 'Contents/Info.plist').write_bytes(plistlib.dumps(helper_info))

    # 6. Compile C utilities (libmbcache.dylib, mb-foreground, mb-guard) + host test harness.
    if MBCACHE_OUT.exists():
        shutil.rmtree(MBCACHE_OUT)
    MBCACHE_OUT.mkdir(parents=True)

    compile_universal_c(
        ROOT / 'Sources/NTFSCache/mbcache.c',
        MBCACHE_OUT / 'libmbcache.dylib',
        arches,
        args.min_macos,
        [
            '-dynamiclib',
            '-Wl,-S',
            '-install_name', '@executable_path/../lib/libmbcache.dylib',
            '-framework', 'IOKit',
            '-framework', 'CoreFoundation',
        ],
        stage_root / 'mbcache',
    )
    shutil.copy2(MBCACHE_OUT / 'libmbcache.dylib', payload_lib / 'libmbcache.dylib')

    # Keep test harness and .build/mbcache/libmbcache.dylib ad-hoc signed so DYLD_INSERT_LIBRARIES
    # works in test-cache.py even when the bundled copy is signed with Hardened Runtime.
    if not args.skip_tests:
        compile_universal_c(
            ROOT / 'Tests/MBCacheTest.c',
            MBCACHE_OUT / 'mbcache-test',
            [host_arch],
            args.min_macos,
            [],
            stage_root / 'mbcache-test',
        )
        codesign_target(MBCACHE_OUT / 'libmbcache.dylib', '-')
        codesign_target(MBCACHE_OUT / 'mbcache-test', '-')

    compile_universal_c(
        ROOT / 'Sources/NTFSCache/mb-foreground.c',
        payload_bin / 'mb-foreground',
        arches,
        args.min_macos,
        ['-Wl,-S'],
        stage_root / 'mb-foreground',
    )
    shutil.copy2(payload_bin / 'mb-foreground', MBCACHE_OUT / 'mb-foreground')

    compile_universal_c(
        ROOT / 'Sources/NTFSCache/mb-guard.c',
        payload_bin / 'mb-guard',
        arches,
        args.min_macos,
        ['-Wl,-S', '-framework', 'DiskArbitration', '-framework', 'CoreFoundation', '-framework', 'IOKit'],
        stage_root / 'mb-guard',
    )
    shutil.copy2(payload_bin / 'mb-guard', MBCACHE_OUT / 'mb-guard')

    # 7. Bundle NTFS wrapper script and static NTFS-3G C utilities.
    shutil.copy2(ROOT / 'Sources/NTFSCache/ntfs-3g-nfs.sh', payload_bin / 'ntfs-3g-nfs')
    (payload_bin / 'ntfs-3g-nfs').chmod(0o755)

    for tool_name in BUNDLED_NTFS_TOOLS:
        src_tool = NTFS_TOOLS / 'bin' / tool_name
        if not src_tool.is_file():
            raise SystemExit(f'missing built NTFS tool: {src_tool}')
        dst_tool = payload_bin / tool_name
        shutil.copy2(src_tool, dst_tool)
        dst_tool.chmod(0o755)

    # 8. Optional opt-in private local FUSE-T binaries (OFF by default for pure GPLv3+ OSS builds).
    if args.bundle_local_fuset:
        sdk = args.fuset_sdk or pathlib.Path('/Library/Application Support/fuse-t')
        build_private_driver(sdk.expanduser().resolve(), payload, licenses_dir, arches, args.min_macos, stage_root)
    else:
        # The local NFS server reuses the portable block, NTFS engine, and direct-linked write cache.
        # It does not link FSKit, libfuse, DYLD_INSERT_LIBRARIES, or any third-party shared library.
        engine = ROOT / 'Sources/FSKitNTFS'
        cache_dir = ROOT / 'Sources/NTFSCache'
        inc = NTFS_TOOLS / 'include'
        compile_universal_c(
            ROOT / 'Sources/LocalNFS/Server.c', payload_bin / 'mb-nfs', arches, args.min_macos,
            ['-D_FILE_OFFSET_BITS=64', '-DHAVE_CONFIG_H', '-DMBCACHE_DIRECT_LINK', '-DMB_USE_MBCACHE',
             '-I', str(inc), '-I', str(inc / 'ntfs-3g'),
             '-I', str(engine), '-I', str(cache_dir),
             str(ROOT / 'Sources/LocalNFS/Protocol.c'),
             str(engine / 'FSKitBlockIO.c'), str(engine / 'NTFS3GVolumeEngine.c'),
             str(cache_dir / 'mbcache.c'),
             str(NTFS_TOOLS / 'lib/libntfs-3g.a'), '-framework', 'IOKit', '-framework', 'CoreFoundation'],
            stage_root / 'mb-nfs',
        )

    # 9. Bundle icons, scripts, localizations (en.lproj / ru.lproj), and GPLv3+ licenses.
    shutil.copy2(ROOT / 'Resources/MountBridge.icns', resources / 'MountBridge.icns')
    shutil.copy2(ROOT / 'LICENSE', resources / 'LICENSE')
    shutil.copy2(ROOT / 'LICENSE', licenses_dir / 'LICENSE')
    notices_path = ROOT / 'THIRD_PARTY_NOTICES.md'
    if not notices_path.is_file():
        raise SystemExit(f'missing required third-party notices file: {notices_path}')
    shutil.copy2(notices_path, licenses_dir / 'THIRD_PARTY_NOTICES.md')
    for lic_name in NTFS_LICENSE_FILES:
        src_lic = NTFS_TOOLS / 'licenses' / lic_name
        if not src_lic.is_file():
            raise SystemExit(f'missing exported NTFS-3G license file: {src_lic}')
        shutil.copy2(src_lic, licenses_dir / lic_name)

    for src_locale in locale_dirs:
        shutil.copytree(src_locale, resources / src_locale.name)

    # Keep developer tools on the build machine. The signed installer also
    # provides the formatter's standalone identity and session checks.
    installer = macos / 'mb-installer'
    compile_universal_swift(
        [ROOT / 'Sources/Installer/Installer.swift', ROOT / 'Sources/Installer/FormatGuard.swift'],
        installer, arches, args.min_macos, ['Security', 'IOKit'], stage_root / 'installer',
    )
    codesign_target(installer, args.sign_identity)
    installer_sha = hashlib.sha256(installer.read_bytes()).hexdigest()
    for script_name in ('install-ntfs.sh', 'format-disk.sh'):
        dst_script = resources / script_name
        template = (ROOT / 'Resources' / script_name).read_text()
        if template.count('@MB_INSTALLER_SHA256@') != 1:
            raise SystemExit(f'expected one installer digest in {script_name}')
        dst_script.write_text(template.replace('@MB_INSTALLER_SHA256@', installer_sha))
        dst_script.chmod(0o755)

    # 10. Embed SMAppService LaunchDaemon plist.
    daemon_plist_name = f'{prefix}.helper.plist'
    daemon_plist = {
        'Label': f'{prefix}.helper',
        'BundleProgram': 'Contents/Resources/NTFSPayload/MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper',
        'RunAtLoad': True,
        'KeepAlive': True,
        'ThrottleInterval': 30,
        'ProcessType': 'Interactive',
        'AssociatedBundleIdentifiers': [f'{prefix}.app', f'{prefix}.ntfs.helper'],
    }
    (launch_daemons / daemon_plist_name).write_bytes(plistlib.dumps(daemon_plist))

    # 11. Build and embed native Apple FSKit Read-Write NTFS module (pure GPLv3+).
    fskit_embedded = False
    embedded_appex: pathlib.Path | None = None
    fskit_entitlements = FSKIT_OUT / 'FSKit.entitlements.plist'
    if want_fskit:
        run(
            sys.executable,
            ROOT / 'Scripts/build-fskit-ntfs.py',
            '--arch', args.arch,
            '--min-macos', fskit_min_macos,
            '--bundle-id-prefix', prefix,
            '--sign-identity', args.sign_identity,
        )
        built_appex = FSKIT_OUT / 'MountBridgeNTFS.appex'
        if not built_appex.is_dir():
            raise SystemExit(f'FSKit extension missing after build-fskit-ntfs.py: {built_appex}')
        extensions_dir = contents / 'Extensions'
        extensions_dir.mkdir(parents=True, exist_ok=True)
        embedded_appex = extensions_dir / 'MountBridgeNTFS.appex'
        shutil.copytree(built_appex, embedded_appex)
        # Align extension version/build number with the enclosing MountBridge.app bundle.
        appex_plist_path = embedded_appex / 'Contents/Info.plist'
        appex_info = plistlib.loads(appex_plist_path.read_bytes())
        appex_info['CFBundleShortVersionString'] = args.version
        appex_info['CFBundleVersion'] = str(args.build_number)
        appex_plist_path.write_bytes(plistlib.dumps(appex_info))
        fskit_embedded = True

    # 12. Write unified MountBridge.app Info.plist.
    app_info = {
        'CFBundleIdentifier': f'{prefix}.app',
        'CFBundleExecutable': 'MountBridge',
        'CFBundleName': 'MountBridge',
        'CFBundleDisplayName': 'MountBridge',
        'CFBundleIconFile': 'MountBridge',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': args.version,
        'CFBundleVersion': str(args.build_number),
        'CFBundleDevelopmentRegion': 'en',
        'CFBundleLocalizations': locale_codes,
        'MBHelperPlistName': daemon_plist_name,
        'LSUIElement': True,
        'LSMinimumSystemVersion': args.min_macos,
        'NSHighResolutionCapable': True,
        'NSHumanReadableCopyright': 'Copyright © 2026 MountBridge Contributors. Licensed under GPL-3.0-or-later.',
        'NSRemovableVolumesUsageDescription': (
            'MountBridge mounts, verifies, formats, and safely ejects selected external drives.'
        ),
        'NSNetworkVolumesUsageDescription': (
            'MountBridge uses a local loopback mount inside this Mac for NTFS write compatibility.'
        ),
        'CFBundleDocumentTypes': [
            {
                'CFBundleTypeName': 'External Drive or Folder',
                'CFBundleTypeRole': 'Viewer',
                'LSHandlerRank': 'Alternate',
                'LSItemContentTypes': ['public.volume', 'public.folder'],
            }
        ],
        'NSServices': [
            {
                'NSMenuItem': {
                    'default': 'Safely Eject Physical Drive with MountBridge',
                },
                'NSMessage': 'ejectFromService',
                'NSPortName': 'MountBridge',
                'NSSendTypes': ['public.file-url'],
                'NSSendFileTypes': ['public.item'],
                'NSRequiredContext': {},
            },
            {
                'NSMenuItem': {
                    'default': 'Check & Repair Drive in MountBridge',
                },
                'NSMessage': 'inspectFromService',
                'NSPortName': 'MountBridge',
                'NSSendTypes': ['public.file-url'],
                'NSSendFileTypes': ['public.item'],
                'NSRequiredContext': {},
            },
        ],
    }
    (contents / 'Info.plist').write_bytes(plistlib.dumps(app_info))

    # 13. Sign inside-out (dylibs & binaries -> helper app -> FSKit appex -> MountBridge.app).
    for candidate in sorted(payload_lib.iterdir()):
        if is_macho_file(candidate):
            codesign_target(candidate, args.sign_identity)
    for candidate in sorted(payload_bin.iterdir()):
        if is_macho_file(candidate):
            codesign_target(candidate, args.sign_identity)
    codesign_target(payload / 'MountBridgeHelper', args.sign_identity)
    codesign_target(helper_app, args.sign_identity, deep_verify=True)
    if embedded_appex is not None:
        if args.fskit_profile:
            profile_src = pathlib.Path(args.fskit_profile).expanduser().resolve()
            if not profile_src.is_file():
                raise SystemExit(f'--fskit-profile not found: {profile_src}')
            shutil.copy2(profile_src, embedded_appex / 'Contents' / 'embedded.provisionprofile')
        codesign_target(
            embedded_appex,
            args.sign_identity,
            entitlements=fskit_entitlements if args.sign_identity != '-' else None,
            deep_verify=True,
        )
    codesign_target(APP, args.sign_identity, deep_verify=True)

    # 14. Verify bundle purity, architectures, and clean system-only linkage.
    audit_bundle(
        APP,
        arches,
        bundle_local_fuset=args.bundle_local_fuset,
        fskit_embedded=fskit_embedded,
    )

    # 15. Run C, replay, write-cache, localization, and FSKit integration test suites unless --skip-tests.
    if not args.skip_tests:
        run(sys.executable, ROOT / 'Scripts/test-localizations.py')
        run(sys.executable, ROOT / 'Scripts/test-installer-rollback.py', APP)
        run(sys.executable, ROOT / 'Scripts/test-preflight.py')
        run(sys.executable, ROOT / 'Scripts/test-replay.py')
        run(
            sys.executable,
            ROOT / 'Scripts/test-cache.py',
            '--build', MBCACHE_OUT,
            '--payload', payload,
        )
        if not args.bundle_local_fuset:
            run(sys.executable, ROOT / "Scripts/test-ntfs.py", "--payload", payload,
                "--mkntfs", NTFS_TOOLS / "bin/mkntfs")
        if fskit_embedded:
            run(
                sys.executable,
                ROOT / 'Scripts/test-fskit-ntfs.py',
                '--arch', args.arch,
                '--min-macos', fskit_min_macos,
            )

    # 16. Optional release DMG creation, signing, notarization, and SHA256SUMS.txt.
    if args.dmg:
        build_dmg(APP, args.version, arch_label, args.sign_identity, args.notarize_profile)

    if stage_root.exists():
        shutil.rmtree(stage_root)

    print(APP)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
