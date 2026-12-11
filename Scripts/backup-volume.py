#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Create and verify a read-only volume backup in a single PAX archive.

The source is never written to.  Identity and mount properties are checked from
diskutil's plist immediately before every phase.  Existing AppleDouble files
are archived as ordinary files; other extended attributes are stored in PAX
headers by bsdtar and verified against the source manifest.
"""

from __future__ import annotations

import argparse
import base64
import ctypes
import ctypes.util
import errno
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import threading
import time
from collections import Counter
from decimal import Decimal
from datetime import datetime
from pathlib import Path
from typing import Iterator


DISKUTIL = "/usr/sbin/diskutil"
BSDTAR = "/usr/bin/tar"
BUFFER_SIZE = 8 * 1024 * 1024
PROGRESS_SECONDS = 30
XATTR_NOFOLLOW = 0x0001

LIBC = ctypes.CDLL(ctypes.util.find_library("c") or None, use_errno=True)
LIBC.listxattr.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
LIBC.listxattr.restype = ctypes.c_ssize_t
LIBC.getxattr.argtypes = [
    ctypes.c_char_p,
    ctypes.c_char_p,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_uint32,
    ctypes.c_int,
]
LIBC.getxattr.restype = ctypes.c_ssize_t


def now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def encode_bytes(value: bytes) -> str:
    return base64.b64encode(value).decode("ascii")


def display_bytes(value: bytes) -> str:
    return os.fsdecode(value)


def sha256_file(path: bytes) -> tuple[str, int]:
    digest = hashlib.sha256()
    total = 0
    with open(path, "rb", buffering=0) as stream:
        while True:
            chunk = stream.read(BUFFER_SIZE)
            if not chunk:
                break
            digest.update(chunk)
            total += len(chunk)
    return digest.hexdigest(), total


def disk_info(path: Path) -> dict:
    proc = subprocess.run(
        [DISKUTIL, "info", "-plist", str(path)],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"diskutil info failed for {path}: "
            f"{proc.stderr.decode('utf-8', 'replace').strip()}"
        )
    return plistlib.loads(proc.stdout)


def sanitize_volume_slug(raw: str | None) -> str:
    """Return a safe, filesystem-friendly slug derived from a volume label."""
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "-", (raw or "").strip()).strip(".-")
    return cleaned[:64] if cleaned else "volume"


def validate_volumes(args: argparse.Namespace) -> tuple[dict, dict]:
    source = disk_info(args.source)
    destination = disk_info(args.destination)

    def require(condition: bool, message: str) -> None:
        if not condition:
            raise RuntimeError(message)

    require(source.get("VolumeUUID") == args.source_uuid, "source UUID mismatch")
    require(source.get("MountPoint") == str(args.source), "source mount point mismatch")
    require(source.get("WritableVolume") is False, "source is not read-only")
    if getattr(args, "source_fs", None):
        require(
            (source.get("FilesystemType") or "").lower() == args.source_fs.lower(),
            f"source filesystem mismatch (expected {args.source_fs}, got {source.get('FilesystemType')})",
        )
    require(destination.get("VolumeUUID") == args.destination_uuid, "destination UUID mismatch")
    require(
        destination.get("MountPoint") == str(args.destination),
        "destination mount point mismatch",
    )
    require(destination.get("WritableVolume") is True, "destination is not writable")
    if getattr(args, "destination_fs", None):
        require(
            (destination.get("FilesystemType") or "").lower() == args.destination_fs.lower(),
            f"destination filesystem mismatch (expected {args.destination_fs}, got {destination.get('FilesystemType')})",
        )
    require(args.source.is_dir(), "source mount point is unavailable")
    require(args.destination.is_dir(), "destination mount point is unavailable")
    return source, destination


class Reporter:
    def __init__(self, local_log: Path, destination_log: Path) -> None:
        self._streams = [
            open(local_log, "a", encoding="utf-8", buffering=1),
            open(destination_log, "a", encoding="utf-8", buffering=1),
        ]
        self._lock = threading.Lock()

    def log(self, message: str) -> None:
        line = f"{now_iso()} {message}"
        with self._lock:
            print(line, flush=True)
            for stream in self._streams:
                stream.write(line + "\n")

    def close(self) -> None:
        for stream in self._streams:
            stream.flush()
            os.fsync(stream.fileno())
            stream.close()


def iter_tree(root: bytes) -> Iterator[tuple[bytes, bytes, os.stat_result]]:
    """Yield (relative raw path, absolute raw path, lstat), including root."""
    yield b"", root, os.lstat(root)
    stack: list[tuple[bytes, bytes]] = [(b"", root)]
    while stack:
        rel_dir, abs_dir = stack.pop()
        with os.scandir(abs_dir) as scan:
            entries = sorted(scan, key=lambda entry: entry.name)
        child_dirs: list[tuple[bytes, bytes]] = []
        for entry in entries:
            name = entry.name
            if not isinstance(name, bytes):
                name = os.fsencode(name)
            rel = name if not rel_dir else rel_dir + b"/" + name
            absolute = os.path.join(abs_dir, name)
            info = entry.stat(follow_symlinks=False)
            yield rel, absolute, info
            if stat.S_ISDIR(info.st_mode):
                child_dirs.append((rel, absolute))
        stack.extend(reversed(child_dirs))


def entry_type(mode: int) -> str:
    if stat.S_ISREG(mode):
        return "file"
    if stat.S_ISDIR(mode):
        return "directory"
    if stat.S_ISLNK(mode):
        return "symlink"
    if stat.S_ISFIFO(mode):
        return "fifo"
    if stat.S_ISCHR(mode):
        return "char_device"
    if stat.S_ISBLK(mode):
        return "block_device"
    if stat.S_ISSOCK(mode):
        return "socket"
    return "unknown"


def read_xattrs(path: bytes, allow_sidecar_eperm: bool) -> tuple[list[dict], str]:
    size = LIBC.listxattr(path, None, 0, XATTR_NOFOLLOW)
    if size < 0:
        error = ctypes.get_errno()
        if error == errno.EPERM and allow_sidecar_eperm:
            return [], "unavailable_eperm_sidecar"
        raise OSError(error, os.strerror(error), display_bytes(path))
    if size == 0:
        return [], "known"
    names_buffer = ctypes.create_string_buffer(size)
    actual = LIBC.listxattr(path, names_buffer, size, XATTR_NOFOLLOW)
    if actual < 0:
        error = ctypes.get_errno()
        if error == errno.EPERM and allow_sidecar_eperm:
            return [], "unavailable_eperm_sidecar"
        raise OSError(error, os.strerror(error), display_bytes(path))
    names = [name for name in names_buffer.raw[:actual].split(b"\0") if name]
    records = []
    for name in sorted(names):
        while True:
            value_size = LIBC.getxattr(path, name, None, 0, 0, XATTR_NOFOLLOW)
            if value_size < 0:
                error = ctypes.get_errno()
                raise OSError(error, os.strerror(error), display_bytes(path))
            value_buffer = ctypes.create_string_buffer(value_size)
            value_actual = LIBC.getxattr(
                path, name, value_buffer, value_size, 0, XATTR_NOFOLLOW
            )
            if value_actual >= 0:
                value = value_buffer.raw[:value_actual]
                break
            error = ctypes.get_errno()
            if error != errno.ERANGE:
                raise OSError(error, os.strerror(error), display_bytes(path))
        records.append(
            {
                "name_b64": encode_bytes(name),
                "size": len(value),
                "sha256": hashlib.sha256(value).hexdigest(),
            }
        )
    return records, "known"


def make_manifest(
    source: Path,
    partial_path: Path,
    final_path: Path,
    main_paths_partial: Path,
    main_paths_final: Path,
    sidecar_paths_partial: Path,
    sidecar_paths_final: Path,
    allocation_block_size: int,
    reporter: Reporter,
) -> dict:
    counts: Counter[str] = Counter()
    logical_bytes = 0
    allocated_bytes = 0
    small_file_count = 0
    empty_file_count = 0
    xattr_unavailable_sidecar_count = 0
    started = time.monotonic()
    last_report = started
    manifest_digest = hashlib.sha256()
    source_raw = os.fsencode(source)

    with open(partial_path, "xb", buffering=1024 * 1024) as output, open(
        main_paths_partial, "xb", buffering=1024 * 1024
    ) as main_paths, open(sidecar_paths_partial, "xb", buffering=1024 * 1024) as sidecar_paths:
        try:
            for relative, absolute, info in iter_tree(source_raw):
                kind = entry_type(info.st_mode)
                is_literal_sidecar = kind == "file" and os.path.basename(relative).startswith(
                    b"._"
                )
                xattrs, xattr_status = read_xattrs(
                    absolute, allow_sidecar_eperm=is_literal_sidecar
                )
                record = {
                    "path_b64": encode_bytes(relative),
                    "path_display": display_bytes(relative),
                    "type": kind,
                    "mode": stat.S_IMODE(info.st_mode),
                    "uid": info.st_uid,
                    "gid": info.st_gid,
                    "size": info.st_size,
                    "mtime_ns": info.st_mtime_ns,
                    "flags": getattr(info, "st_flags", 0),
                    "xattrs": xattrs,
                    "xattrs_status": xattr_status,
                }
                if kind == "file":
                    digest, bytes_read = sha256_file(absolute)
                    if bytes_read != info.st_size:
                        raise RuntimeError(
                            f"short read: {display_bytes(relative)!r}: "
                            f"expected {info.st_size}, read {bytes_read}"
                        )
                    record["sha256"] = digest
                    logical_bytes += bytes_read
                    if info.st_size < allocation_block_size:
                        small_file_count += 1
                    if info.st_size == 0:
                        empty_file_count += 1
                elif kind == "symlink":
                    target = os.readlink(absolute)
                    if not isinstance(target, bytes):
                        target = os.fsencode(target)
                    record["link_target_b64"] = encode_bytes(target)
                counts[kind] += 1
                archive_path = b"." if not relative else b"./" + relative
                if xattr_status == "unavailable_eperm_sidecar":
                    xattr_unavailable_sidecar_count += 1
                    sidecar_paths.write(archive_path + b"\0")
                else:
                    main_paths.write(archive_path + b"\0")
                allocated_bytes += getattr(info, "st_blocks", 0) * 512
                line = json.dumps(
                    record, ensure_ascii=True, sort_keys=True, separators=(",", ":")
                ).encode("utf-8") + b"\n"
                output.write(line)
                manifest_digest.update(line)

                current = time.monotonic()
                if current - last_report >= PROGRESS_SECONDS:
                    elapsed = max(current - started, 0.001)
                    reporter.log(
                        "manifest progress: "
                        f"entries={sum(counts.values()):,}, "
                        f"file_bytes={logical_bytes:,}, "
                        f"rate={logical_bytes / elapsed / 1024 / 1024:.1f} MiB/s"
                    )
                    last_report = current
            output.flush()
            os.fsync(output.fileno())
            main_paths.flush()
            os.fsync(main_paths.fileno())
            sidecar_paths.flush()
            os.fsync(sidecar_paths.fileno())
        except Exception:
            reporter.log("manifest failed; partial file retained")
            raise

    os.rename(partial_path, final_path)
    os.rename(main_paths_partial, main_paths_final)
    os.rename(sidecar_paths_partial, sidecar_paths_final)
    elapsed = time.monotonic() - started
    result = {
        "entries": sum(counts.values()),
        "counts": dict(counts),
        "read_errors": 0,
        "skipped_entries": 0,
        "logical_file_bytes": logical_bytes,
        "allocated_bytes": allocated_bytes,
        "allocation_block_size": allocation_block_size,
        "small_file_count_below_allocation_block": small_file_count,
        "empty_file_count": empty_file_count,
        "xattr_unavailable_eperm_sidecar_count": xattr_unavailable_sidecar_count,
        "manifest_sha256": manifest_digest.hexdigest(),
        "elapsed_seconds": round(elapsed, 3),
    }
    reporter.log(
        "manifest complete: "
        f"entries={result['entries']:,}, files={counts['file']:,}, "
        f"file_bytes={logical_bytes:,}, allocated_bytes={allocated_bytes:,}, "
        f"small_files_lt_{allocation_block_size}={small_file_count:,}, "
        f"empty_files={empty_file_count:,}, "
        f"sidecar_xattr_eperm={xattr_unavailable_sidecar_count:,}, "
        f"sha256={result['manifest_sha256']}"
    )
    return result


def create_archive(
    source: Path,
    main_paths: Path,
    sidecar_paths: Path,
    sidecar_count: int,
    partial_path: Path,
    final_path: Path,
    stderr_path: Path,
    reporter: Reporter,
) -> dict:
    main_command = [
        BSDTAR,
        "-c",
        "--format",
        "pax",
        "--no-mac-metadata",
        "--xattrs",
        "--acls",
        "--fflags",
        "--no-recursion",
        "-C",
        str(source),
        "--null",
        "-T",
        str(main_paths),
        "-f",
        str(partial_path),
    ]
    started = time.monotonic()
    last_report = started
    with open(stderr_path, "xb", buffering=1024 * 1024) as errors:
        environment = os.environ.copy()
        # Keep literal ._ files as ordinary payloads.  --xattrs independently
        # stores file xattrs/resource forks in PAX headers.
        environment["COPYFILE_DISABLE"] = "1"
        proc = subprocess.Popen(
            main_command, stdout=subprocess.DEVNULL, stderr=errors, env=environment
        )
        while proc.poll() is None:
            time.sleep(1)
            current = time.monotonic()
            if current - last_report >= PROGRESS_SECONDS:
                archive_bytes = partial_path.stat().st_size if partial_path.exists() else 0
                reporter.log(f"archive progress: bytes={archive_bytes:,}")
                last_report = current
        return_code = proc.wait()
    if return_code != 0:
        raise RuntimeError(
            f"bsdtar exited with status {return_code}; see {stderr_path}"
        )
    if stderr_path.stat().st_size:
        raise RuntimeError(f"bsdtar emitted diagnostics; see {stderr_path}")

    if sidecar_count:
        append_command = [
            BSDTAR,
            "-r",
            "--format",
            "pax",
            "--no-mac-metadata",
            "--no-xattrs",
            "--no-acls",
            "--fflags",
            "--no-recursion",
            "-C",
            str(source),
            "--null",
            "-T",
            str(sidecar_paths),
            "-f",
            str(partial_path),
        ]
        reporter.log(
            f"archive append: literal sidecars without xattr query={sidecar_count:,}"
        )
        with open(stderr_path, "ab", buffering=1024 * 1024) as errors:
            appended = subprocess.run(
                append_command,
                stdout=subprocess.DEVNULL,
                stderr=errors,
                env=environment,
                check=False,
            )
        if appended.returncode != 0:
            raise RuntimeError(
                f"bsdtar sidecar append exited with status {appended.returncode}; "
                f"see {stderr_path}"
            )
        if stderr_path.stat().st_size:
            raise RuntimeError(f"bsdtar emitted diagnostics; see {stderr_path}")

    with open(partial_path, "rb+") as archive_stream:
        archive_stream.flush()
        os.fsync(archive_stream.fileno())
    reporter.log("archive payload written; computing whole-archive SHA-256")
    digest_hex, total = sha256_file(os.fsencode(partial_path))
    os.rename(partial_path, final_path)
    elapsed = time.monotonic() - started
    result = {
        "archive_bytes": total,
        "archive_sha256": digest_hex,
        "elapsed_seconds": round(elapsed, 3),
        "format": "pax",
        "compression": "none",
        "bsdtar_flags": [
            "--no-mac-metadata",
            "--xattrs",
            "--acls",
            "--fflags",
        ],
        "bsdtar_diagnostics_bytes": 0,
        "sidecars_appended_without_xattr_query": sidecar_count,
        "skipped_entries": 0,
    }
    reporter.log(
        "archive complete: "
        f"bytes={total:,}, sha256={result['archive_sha256']}"
    )
    return result


def load_manifest(path: Path) -> dict[bytes, dict]:
    entries: dict[bytes, dict] = {}
    with open(path, "rb") as stream:
        for line_number, line in enumerate(stream, 1):
            record = json.loads(line)
            relative = base64.b64decode(record["path_b64"], validate=True)
            if relative in entries:
                raise RuntimeError(f"duplicate path in manifest at line {line_number}")
            entries[relative] = record
    return entries


def archive_relative_path(name: str) -> bytes:
    if name in (".", "./"):
        return b""
    if name.startswith("./"):
        name = name[2:]
    if name.startswith("/") or name == ".." or name.startswith("../"):
        raise RuntimeError(f"unsafe archive path: {name!r}")
    return os.fsencode(name)


def verify_xattrs(member: tarfile.TarInfo, record: dict) -> None:
    for expected in record["xattrs"]:
        name = os.fsdecode(base64.b64decode(expected["name_b64"], validate=True))
        key = "LIBARCHIVE.xattr." + name
        encoded = member.pax_headers.get(key)
        if encoded is None:
            raise RuntimeError(f"missing archived xattr {name!r} for {member.name!r}")
        try:
            # libarchive writes unpadded base64 in LIBARCHIVE.xattr.* PAX keys.
            padded = encoded + "=" * (-len(encoded) % 4)
            value = base64.b64decode(padded, validate=True)
        except Exception as error:
            raise RuntimeError(
                f"invalid archived xattr {name!r} for {member.name!r}"
            ) from error
        if len(value) != expected["size"]:
            raise RuntimeError(f"xattr size mismatch for {member.name!r}: {name!r}")
        if hashlib.sha256(value).hexdigest() != expected["sha256"]:
            raise RuntimeError(f"xattr digest mismatch for {member.name!r}: {name!r}")


def verify_archive(archive: Path, manifest: Path, reporter: Reporter) -> dict:
    expected = load_manifest(manifest)
    seen: set[bytes] = set()
    counts: Counter[str] = Counter()
    verified_bytes = 0
    started = time.monotonic()
    last_report = started

    with tarfile.open(archive, mode="r|") as tar:
        for member in tar:
            relative = archive_relative_path(member.name)
            if relative in seen:
                raise RuntimeError(f"duplicate archive member: {member.name!r}")
            seen.add(relative)
            record = expected.get(relative)
            if record is None:
                raise RuntimeError(f"unexpected archive member: {member.name!r}")

            if member.isfile():
                actual_type = "file"
            elif member.isdir():
                actual_type = "directory"
            elif member.issym():
                actual_type = "symlink"
            elif member.isfifo():
                actual_type = "fifo"
            elif member.ischr():
                actual_type = "char_device"
            elif member.isblk():
                actual_type = "block_device"
            else:
                actual_type = "unknown"
            if actual_type != record["type"]:
                raise RuntimeError(
                    f"type mismatch for {member.name!r}: "
                    f"archive={actual_type}, source={record['type']}"
                )
            if stat.S_IMODE(member.mode) != record["mode"]:
                raise RuntimeError(f"mode mismatch for {member.name!r}")
            if member.uid != record["uid"] or member.gid != record["gid"]:
                raise RuntimeError(
                    f"owner mismatch for {member.name!r}: "
                    f"archive={member.uid}:{member.gid}, "
                    f"source={record['uid']}:{record['gid']}"
                )
            pax_mtime = member.pax_headers.get("mtime")
            archived_mtime_ns = (
                int(Decimal(pax_mtime) * 1_000_000_000)
                if pax_mtime is not None
                else int(member.mtime) * 1_000_000_000
            )
            if archived_mtime_ns != record["mtime_ns"]:
                raise RuntimeError(
                    f"mtime mismatch for {member.name!r}: "
                    f"archive={archived_mtime_ns}, source={record['mtime_ns']}"
                )
            if record["flags"] and not any(
                key in member.pax_headers
                for key in ("SCHILY.fflags", "LIBARCHIVE.fflags")
            ):
                raise RuntimeError(f"file flags missing for {member.name!r}")
            if member.size != record["size"] and actual_type == "file":
                raise RuntimeError(f"size mismatch for {member.name!r}")
            verify_xattrs(member, record)

            if actual_type == "file":
                extracted = tar.extractfile(member)
                if extracted is None:
                    raise RuntimeError(f"cannot read archive member: {member.name!r}")
                digest = hashlib.sha256()
                member_bytes = 0
                while True:
                    chunk = extracted.read(BUFFER_SIZE)
                    if not chunk:
                        break
                    digest.update(chunk)
                    member_bytes += len(chunk)
                if member_bytes != record["size"]:
                    raise RuntimeError(f"short archive member: {member.name!r}")
                if digest.hexdigest() != record["sha256"]:
                    raise RuntimeError(f"content digest mismatch for {member.name!r}")
                verified_bytes += member_bytes
            elif actual_type == "symlink":
                expected_target = base64.b64decode(
                    record["link_target_b64"], validate=True
                )
                if os.fsencode(member.linkname) != expected_target:
                    raise RuntimeError(f"symlink target mismatch for {member.name!r}")
            counts[actual_type] += 1

            current = time.monotonic()
            if current - last_report >= PROGRESS_SECONDS:
                elapsed = max(current - started, 0.001)
                reporter.log(
                    "verification progress: "
                    f"entries={len(seen):,}/{len(expected):,}, "
                    f"file_bytes={verified_bytes:,}, "
                    f"rate={verified_bytes / elapsed / 1024 / 1024:.1f} MiB/s"
                )
                last_report = current

    missing = set(expected) - seen
    if missing:
        samples = [display_bytes(item) for item in sorted(missing)[:10]]
        raise RuntimeError(f"archive is missing {len(missing)} entries; samples={samples!r}")
    elapsed = time.monotonic() - started
    result = {
        "verified_entries": len(seen),
        "verified_file_bytes": verified_bytes,
        "counts": dict(counts),
        "elapsed_seconds": round(elapsed, 3),
        "missing_entries": 0,
        "unexpected_entries": 0,
        "content_mismatches": 0,
        "skipped_entries": 0,
        "result": "pass",
    }
    reporter.log(
        "verification complete: "
        f"entries={len(seen):,}, file_bytes={verified_bytes:,}, result=PASS"
    )
    return result


def write_json(path: Path, value: dict) -> None:
    temporary = path.with_name(path.name + ".partial")
    with open(temporary, "x", encoding="utf-8") as output:
        json.dump(value, output, ensure_ascii=False, indent=2, sort_keys=True)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.rename(temporary, path)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True, help="Read-only source volume mount point")
    parser.add_argument("--source-uuid", required=True, help="Expected source VolumeUUID")
    parser.add_argument("--destination", type=Path, required=True, help="Writable destination volume mount point")
    parser.add_argument("--destination-uuid", required=True, help="Expected destination VolumeUUID")
    parser.add_argument("--local-report-dir", type=Path, required=True, help="Directory for local JSON/log reports")
    parser.add_argument("--name", default=None, help="Optional backup slug (defaults to source volume name)")
    parser.add_argument("--source-fs", default=None, help="Optional expected source filesystem type (e.g. exfat, ntfs)")
    parser.add_argument("--destination-fs", default=None, help="Optional expected destination filesystem type")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    args.source = Path(os.path.abspath(args.source))
    args.destination = Path(os.path.abspath(args.destination))
    args.local_report_dir.mkdir(parents=True, exist_ok=True)

    source_info, destination_info = validate_volumes(args)
    timestamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    slug = sanitize_volume_slug(args.name or source_info.get("VolumeName") or args.source.name)
    backup_dir = args.destination / f"MountBridge-{slug}-backup-{timestamp}"
    backup_dir.mkdir(mode=0o700)
    local_stem = args.local_report_dir / f"mountbridge-{slug}-backup-{timestamp}"
    reporter = Reporter(local_stem.with_suffix(".log"), backup_dir / "backup.log")

    report = {
        "schema": "MountBridge-volume-backup-v1",
        "started_at": now_iso(),
        "status": "running",
        "backup_directory": str(backup_dir),
        "restore_notes": [
            "Extract data and metadata with bsdtar --xattrs --acls --fflags.",
            "On macOS, bsdtar extraction can consume or hide literal ._ archive members even with --no-mac-metadata. Materialize literal ._ members separately from the PAX archive, then restore their recorded mode and mtime. The fixture test verifies this combined recovery path with identical before/after manifests.",
        ],
        "source": {
            key: source_info.get(key)
            for key in (
                "VolumeName",
                "VolumeUUID",
                "MountPoint",
                "WritableVolume",
                "FilesystemType",
                "FilesystemName",
                "TotalSize",
                "FreeSpace",
                "VolumeAllocationBlockSize",
                "DeviceIdentifier",
                "ParentWholeDisk",
            )
        },
        "destination": {
            key: destination_info.get(key)
            for key in (
                "VolumeName",
                "VolumeUUID",
                "MountPoint",
                "WritableVolume",
                "FilesystemType",
                "FilesystemName",
                "TotalSize",
                "FreeSpace",
                "VolumeAllocationBlockSize",
                "DeviceIdentifier",
                "ParentWholeDisk",
            )
        },
    }
    destination_report = backup_dir / "report.json"
    local_report = local_stem.with_suffix(".json")
    try:
        reporter.log(f"backup directory: {backup_dir}")
        reporter.log("phase 1/3: source SHA-256 manifest")
        validate_volumes(args)
        free_before = shutil.disk_usage(args.destination).free
        report["destination_free_bytes_before"] = free_before
        manifest = backup_dir / "source-manifest.sha256.jsonl"
        main_paths = backup_dir / "archive-main.paths0"
        sidecar_paths = backup_dir / "archive-sidecars-no-xattr.paths0"
        report["manifest"] = make_manifest(
            args.source,
            manifest.with_name(manifest.name + ".partial"),
            manifest,
            main_paths.with_name(main_paths.name + ".partial"),
            main_paths,
            sidecar_paths.with_name(sidecar_paths.name + ".partial"),
            sidecar_paths,
            int(source_info.get("VolumeAllocationBlockSize") or 131072),
            reporter,
        )
        report["manifest"]["path"] = str(manifest)

        required = report["manifest"]["logical_file_bytes"] + 1024 * 1024 * 1024
        current_free = shutil.disk_usage(args.destination).free
        if current_free < required:
            raise RuntimeError(
                f"insufficient destination space: free={current_free}, required={required}"
            )

        reporter.log("phase 2/3: PAX archive creation")
        validate_volumes(args)
        archive = backup_dir / f"{slug}-full.pax.tar"
        report["archive"] = create_archive(
            args.source,
            main_paths,
            sidecar_paths,
            report["manifest"]["xattr_unavailable_eperm_sidecar_count"],
            archive.with_name(archive.name + ".partial"),
            archive,
            backup_dir / "bsdtar.stderr.log",
            reporter,
        )
        report["archive"]["path"] = str(archive)

        reporter.log("phase 3/3: independent archive payload verification")
        validate_volumes(args)
        report["verification"] = verify_archive(archive, manifest, reporter)
        report["destination_free_bytes_after"] = shutil.disk_usage(args.destination).free
        report["finished_at"] = now_iso()
        report["status"] = "verified"
        write_json(destination_report, report)
        write_json(local_report, report)
        reporter.log(f"SUCCESS: verified backup report={destination_report}")
        reporter.log(f"local report={local_report}")
        return 0
    except Exception as error:
        report["finished_at"] = now_iso()
        report["status"] = "failed"
        report["error"] = f"{type(error).__name__}: {error}"
        try:
            write_json(destination_report, report)
            write_json(local_report, report)
        except Exception as report_error:
            print(f"could not write failure report: {report_error}", file=sys.stderr)
        reporter.log(f"FAILED: {type(error).__name__}: {error}")
        return 1
    finally:
        reporter.close()


if __name__ == "__main__":
    raise SystemExit(main())
