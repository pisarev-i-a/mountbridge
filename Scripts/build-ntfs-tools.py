#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic builder for MountBridge's static NTFS-3G library and C tools.

Builds libntfs-3g.a and all NTFS C tools directly from the SHA-256 pinned
NTFS-3G 2026.7.7 source tarball using Apple Command Line Tools only (no
Homebrew, no Xcode, no libintl, no host /Library/PrivilegedHelperTools reads).

Outputs under .build/ntfs-tools/:
  bin/       ntfs-preflight, ntfs-fixture, ntfs-replay, ntfs-undo,
             ntfs-undo-test, mkntfs, ntfscp
  lib/       libntfs-3g.a
  include/   config.h, ntfs-3g/*.h (and other headers from include/)
  licenses/  NTFS-COPYING, NTFS-COPYING.LIB, NTFS-AUTHORS

Also mirrors the signed binaries into .build/ntfs-replay/bin/ for compatibility
with existing scripts. Compiles only; never opens a disk.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import platform
import shutil
import subprocess
import tarfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
TARBALL = ROOT / 'Resources/LocalNTFS/ntfs-3g_ntfsprogs-2026.7.7.tgz'
DIGEST = 'd67b769025d32860549d35c2147e45024d172f81c540d750390ce3602c059dab'
WORK = ROOT / '.build/ntfs-src'
OUT = ROOT / '.build/ntfs-tools'
COMPAT_BIN = ROOT / '.build/ntfs-replay/bin'

TOOLS = [
    'ntfs-preflight',
    'ntfs-fixture',
    'ntfs-replay',
    'ntfs-undo',
    'ntfs-undo-test',
    'mkntfs',
    'ntfscp',
]

GPL_MODIFICATION_NOTICE = (
    '/* Modified by MountBridge Contributors (2026-12-10): '
    'route writable ntfs_mount through mb_undo_mount. */\n'
)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        '--arch',
        choices=('host', 'universal'),
        default='host',
        help='Target architecture slice(s): host (default) or universal (arm64 + x86_64 via lipo).',
    )
    parser.add_argument(
        '--min-macos',
        default='14.0',
        help='Minimum macOS deployment target (default: 14.0).',
    )
    parser.add_argument(
        '--sign-identity',
        default='-',
        help='Codesign identity ("-" for ad-hoc, or Developer ID with hardened runtime + timestamp).',
    )
    return parser.parse_args()


def run(*args, cwd: pathlib.Path = ROOT, env: dict[str, str] | None = None, log: pathlib.Path | None = None) -> None:
    cmd = [str(a) for a in args]
    run_env = env if env is not None else dict(os.environ, ZERO_AR_DATE='1')
    with (open(log, 'w', encoding='utf-8') if log else open(os.devnull, 'w')) as stream:
        proc = subprocess.run(cmd, cwd=cwd, env=run_env, stdout=stream, stderr=subprocess.STDOUT)
    if proc.returncode != 0:
        detail = ''
        if log and log.is_file():
            lines = log.read_text(encoding='utf-8', errors='replace').splitlines()
            tail = '\n'.join(lines[-25:])
            detail = f'\n--- tail of {log} ---\n{tail}'
        raise SystemExit(f'command failed ({proc.returncode}): {" ".join(cmd)}{detail}')


def verify_tarball(tarball: pathlib.Path, expected_sha256: str) -> None:
    if not tarball.is_file():
        raise SystemExit(f'missing pinned NTFS-3G source tarball: {tarball}')
    actual = hashlib.sha256(tarball.read_bytes()).hexdigest()
    if actual != expected_sha256:
        raise SystemExit(f'unexpected NTFS-3G tarball SHA-256: {actual} (expected {expected_sha256})')


def safe_extract(tarball: pathlib.Path, dest: pathlib.Path) -> pathlib.Path:
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    dest_resolved = dest.resolve()
    with tarfile.open(tarball, mode='r:gz') as archive:
        members = archive.getmembers()
        for member in members:
            posix = pathlib.PurePosixPath(member.name)
            if (
                member.name.startswith('/')
                or '..' in posix.parts
                or member.issym()
                or member.islnk()
                or not (member.isfile() or member.isdir())
            ):
                raise SystemExit(f'unsafe archive member refused: {member.name}')
            target = (dest_resolved / member.name).resolve()
            if target != dest_resolved and dest_resolved not in target.parents:
                raise SystemExit(f'archive member escapes work directory: {member.name}')
            member.mode &= 0o777
        archive.extractall(dest_resolved, members=members)
    src = dest_resolved / 'ntfs-3g-2026.7.7'
    if not src.is_dir():
        raise SystemExit(f'expected source directory missing after extraction: {src}')
    return src


def verify_macho_binary(path: pathlib.Path) -> None:
    magic = path.read_bytes()[:4]
    valid_magics = {
        b'\xcf\xfa\xed\xfe',  # MH_MAGIC_64 (little-endian)
        b'\xfe\xed\xfa\xcf',  # MH_CIGAM_64
        b'\xca\xfe\xba\xbe',  # FAT_MAGIC
        b'\xbe\xba\xfe\xca',  # FAT_CIGAM
    }
    if magic not in valid_magics:
        raise SystemExit(f'expected Mach-O executable, got non-Mach-O file: {path}')


def verify_system_dylibs_only(path: pathlib.Path) -> None:
    output = subprocess.check_output(['/usr/bin/otool', '-L', str(path)], text=True)
    for line in output.splitlines():
        # Skip Mach-O / fat-slice header lines (e.g. "<path> (architecture arm64):").
        if not line.startswith(('\t', ' ')):
            continue
        dep = line.strip().split(' (', 1)[0]
        if not dep:
            continue
        if not (dep.startswith('/usr/lib/') or dep.startswith('/System/Library/')):
            raise SystemExit(f'non-system dynamic library dependency in {path.name}: {dep}')


def codesign_binary(path: pathlib.Path, identity: str) -> None:
    cmd = ['/usr/bin/codesign', '--force', '--sign', identity]
    if identity != '-':
        cmd.extend(['--options', 'runtime', '--timestamp'])
    cmd.append(str(path))
    run(*cmd)
    run('/usr/bin/codesign', '--verify', '--strict', path)


def build_arch_slice(arch: str, host_arch: str, min_macos: str) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path]:
    """Build libntfs-3g.a and all 7 tools for one architecture slice.

    Returns (src_dir, lib_path, bin_dir).
    """
    arch_work = WORK / arch
    src = safe_extract(TARBALL, arch_work / 'src')
    stub = arch_work / 'stub-bin'
    stub.mkdir(parents=True, exist_ok=True)
    pkg_config = stub / 'pkg-config'
    pkg_config.write_text(
        '#!/bin/sh\n'
        'case "$1" in\n'
        '  --version) echo 0.29.2 ;;\n'
        '  --atleast-pkgconfig-version) exit 0 ;;\n'
        '  *) exit 1 ;;\n'
        'esac\n',
        encoding='utf-8',
    )
    pkg_config.chmod(0o755)

    target_flags = ['-arch', arch, f'-mmacosx-version-min={min_macos}']
    flag_str = f'-arch {arch} -mmacosx-version-min={min_macos}'
    # Hermetic Apple-CLT-only environment: no Homebrew/MacPorts paths, no libintl, reproducible ar dates.
    env = {
        'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
        'HOME': str(arch_work),
        'TMPDIR': os.environ.get('TMPDIR', '/tmp'),
        'PKG_CONFIG': str(pkg_config),
        'CC': '/usr/bin/clang',
        'CXX': '/usr/bin/clang++',
        'CFLAGS': f'{flag_str} -O2',
        'LDFLAGS': flag_str,
        'ZERO_AR_DATE': '1',
    }

    jobs = max(1, min(((os.cpu_count() or 4) * 3) // 4, 8))
    run(
        './configure',
        f'--build={host_arch}-apple-darwin',
        f'--host={arch}-apple-darwin',
        '--disable-ntfs-3g',
        '--disable-crypto',
        '--enable-extras',
        '--enable-static',
        '--disable-shared',
        '--disable-ldconfig',
        '--disable-mtab',
        '--without-uuid',
        '--without-hd',
        'ac_cv_header_libintl_h=no',
        'ac_cv_search_gettext=no',
        'ac_cv_lib_intl_gettext=no',
        cwd=src,
        env=env,
        log=arch_work / 'configure.log',
    )
    run('make', f'-j{jobs}', '-C', 'libntfs-3g', cwd=src, env=env, log=arch_work / 'make-lib.log')
    run('make', f'-j{jobs}', '-C', 'ntfsprogs', 'mkntfs', 'ntfscp', cwd=src, env=env, log=arch_work / 'make-progs.log')

    lib = src / 'libntfs-3g/.libs/libntfs-3g.a'
    if not lib.is_file():
        raise SystemExit(f'missing static library: {lib}')

    # Patch ntfsrecover.c -> ntfs-replay.c with an explicit GPLv3 §5(a) / GPLv2 §2(a) modification notice.
    progs = src / 'ntfsprogs'
    recover_text = (progs / 'ntfsrecover.c').read_text(encoding='utf-8')
    needle = 'ctx->vol = ntfs_mount(device_name,'
    include = '#include "ntfsrecover.h"\n'
    if recover_text.count(needle) != 1 or recover_text.count(include) != 1:
        raise SystemExit('ntfsrecover.c layout changed; review the undo-mount patch')
    patched = (
        GPL_MODIFICATION_NOTICE
        + recover_text
        .replace(needle, 'ctx->vol = mb_undo_mount(device_name,')
        .replace(include, include + '#include "undo.h"\n')
    )
    (progs / 'ntfs-replay.c').write_text(patched, encoding='utf-8')

    arch_bin = arch_work / 'bin'
    arch_bin.mkdir(parents=True, exist_ok=True)

    include_flags = ['-I', src, '-I', src / 'include', '-I', src / 'include/ntfs-3g']
    strict_flags = [
        *target_flags,
        '-Wl,-S',
        '-O2',
        '-Wall',
        '-Wextra',
        '-Werror',
        '-D_FILE_OFFSET_BITS=64',
        '-DHAVE_CONFIG_H',
        *include_flags,
    ]
    upstream_flags = [
        *target_flags,
        '-Wl,-S',
        '-O2',
        '-Wall',
        '-D_FILE_OFFSET_BITS=64',
        '-DHAVE_CONFIG_H',
        *include_flags,
        '-I', progs,
        '-I', ROOT / 'Sources/NTFSReplay',
    ]

    # 1. ntfs-preflight (MountBridge C)
    run(
        '/usr/bin/clang',
        *strict_flags,
        ROOT / 'Sources/NTFSPreflight.c',
        lib,
        '-framework', 'CoreFoundation',
        '-o', arch_bin / 'ntfs-preflight',
        env=env,
        log=arch_work / 'cc-preflight.log',
    )

    # 2. ntfs-fixture (MountBridge test fixture builder)
    run(
        '/usr/bin/clang',
        *strict_flags,
        ROOT / 'Tests/NTFSFixture.c',
        lib,
        '-framework', 'CoreFoundation',
        '-o', arch_bin / 'ntfs-fixture',
        env=env,
        log=arch_work / 'cc-fixture.log',
    )

    # 3. Compile Sources/NTFSReplay/undo.c strictly, then link ntfs-replay with upstream ntfsprogs sources.
    undo_obj = arch_work / 'undo.o'
    run(
        '/usr/bin/clang',
        *target_flags,
        '-O2', '-Wall', '-Wextra', '-Werror',
        '-D_FILE_OFFSET_BITS=64', '-DHAVE_CONFIG_H',
        *include_flags,
        '-I', ROOT / 'Sources/NTFSReplay',
        '-c', ROOT / 'Sources/NTFSReplay/undo.c',
        '-o', undo_obj,
        env=env,
        log=arch_work / 'cc-undo-obj.log',
    )
    run(
        '/usr/bin/clang',
        *upstream_flags,
        progs / 'playlog.c',
        progs / 'ntfs-replay.c',
        progs / 'utils.c',
        undo_obj,
        lib,
        '-framework', 'CoreFoundation',
        '-o', arch_bin / 'ntfs-replay',
        env=env,
        log=arch_work / 'cc-replay.log',
    )

    # 4. ntfs-undo (standalone C binary, no libntfs-3g dependency)
    run(
        '/usr/bin/clang',
        *target_flags,
        '-Wl,-S',
        '-O2', '-Wall', '-Wextra', '-Werror',
        '-D_FILE_OFFSET_BITS=64',
        ROOT / 'Sources/NTFSUndo.c',
        '-o', arch_bin / 'ntfs-undo',
        env=env,
        log=arch_work / 'cc-undo.log',
    )

    # 5. ntfs-undo-test
    run(
        '/usr/bin/clang',
        *strict_flags,
        '-I', ROOT / 'Sources/NTFSReplay',
        ROOT / 'Tests/NTFSUndoTest.c',
        undo_obj,
        lib,
        '-framework', 'CoreFoundation',
        '-o', arch_bin / 'ntfs-undo-test',
        env=env,
        log=arch_work / 'cc-undo-test.log',
    )

    # 6 & 7. mkntfs and ntfscp built statically from ntfsprogs
    for prog_name in ('mkntfs', 'ntfscp'):
        candidate = progs / prog_name
        if not candidate.is_file():
            raise SystemExit(f'missing compiled ntfsprogs binary: {candidate}')
        verify_macho_binary(candidate)
        dest = arch_bin / prog_name
        shutil.copy2(candidate, dest)
        run('/usr/bin/strip', '-S', dest, env=env)

    return src, lib, arch_bin


def export_headers(src: pathlib.Path, include_out: pathlib.Path) -> None:
    include_out.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src / 'config.h', include_out / 'config.h')
    src_include = src / 'include'
    for header in sorted(src_include.rglob('*.h')):
        rel = header.relative_to(src_include)
        dest = include_out / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(header, dest)


def export_licenses(src: pathlib.Path, licenses_out: pathlib.Path) -> None:
    licenses_out.mkdir(parents=True, exist_ok=True)
    mapping = {
        'COPYING': 'NTFS-COPYING',
        'COPYING.LIB': 'NTFS-COPYING.LIB',
        'AUTHORS': 'NTFS-AUTHORS',
    }
    for src_name, dst_name in mapping.items():
        source_file = src / src_name
        if not source_file.is_file():
            raise SystemExit(f'expected license/credits file missing in tarball: {source_file}')
        shutil.copy2(source_file, licenses_out / dst_name)


def main() -> int:
    args = parse_args()
    host_arch = platform.machine()
    if host_arch not in ('arm64', 'x86_64'):
        raise SystemExit(f'unsupported macOS architecture: {host_arch}')

    verify_tarball(TARBALL, DIGEST)
    arches = [host_arch] if args.arch == 'host' else ['arm64', 'x86_64']

    if WORK.exists():
        shutil.rmtree(WORK)
    WORK.mkdir(parents=True)

    slices: dict[str, tuple[pathlib.Path, pathlib.Path, pathlib.Path]] = {}
    for arch in arches:
        slices[arch] = build_arch_slice(arch, host_arch, args.min_macos)

    if OUT.exists():
        shutil.rmtree(OUT)
    out_bin = OUT / 'bin'
    out_lib = OUT / 'lib'
    out_include = OUT / 'include'
    out_licenses = OUT / 'licenses'
    out_bin.mkdir(parents=True)
    out_lib.mkdir(parents=True)

    # Assemble single-arch or universal (lipo) static library and binaries.
    if len(arches) == 1:
        primary_src, primary_lib, primary_bin = slices[arches[0]]
        shutil.copy2(primary_lib, out_lib / 'libntfs-3g.a')
        for tool in TOOLS:
            shutil.copy2(primary_bin / tool, out_bin / tool)
    else:
        primary_src = slices[host_arch][0]
        run(
            '/usr/bin/lipo',
            '-create',
            *(slices[a][1] for a in arches),
            '-output',
            out_lib / 'libntfs-3g.a',
        )
        for tool in TOOLS:
            run(
                '/usr/bin/lipo',
                '-create',
                *(slices[a][2] / tool for a in arches),
                '-output',
                out_bin / tool,
            )

    export_headers(primary_src, out_include)
    export_licenses(primary_src, out_licenses)

    # Verify hermetic linkage and sign every output binary.
    for tool in TOOLS:
        binary = out_bin / tool
        binary.chmod(0o755)
        verify_macho_binary(binary)
        verify_system_dylibs_only(binary)
        codesign_binary(binary, args.sign_identity)

    # Preserve backward-compatible .build/ntfs-replay/bin/ with regular signed copies (no symlinks).
    if COMPAT_BIN.exists():
        shutil.rmtree(COMPAT_BIN)
    COMPAT_BIN.mkdir(parents=True)
    for tool in TOOLS:
        shutil.copy2(out_bin / tool, COMPAT_BIN / tool)

    print(OUT)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
