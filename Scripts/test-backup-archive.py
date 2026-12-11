#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Small local fixture for backup-volume.py's PAX and xattr handling."""

from __future__ import annotations

import base64
import ctypes
import ctypes.util
import hashlib
import importlib.util
import os
import stat
import subprocess
import tarfile
import tempfile
from decimal import Decimal
from pathlib import Path


SCRIPT = Path(__file__).with_name("backup-volume.py")
SPEC = importlib.util.spec_from_file_location("backup_volume", SCRIPT)
assert SPEC and SPEC.loader
backup = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(backup)

LIBC = ctypes.CDLL(ctypes.util.find_library("c") or None, use_errno=True)
LIBC.setxattr.argtypes = [
    ctypes.c_char_p,
    ctypes.c_char_p,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_uint32,
    ctypes.c_int,
]
LIBC.setxattr.restype = ctypes.c_int


def set_xattr(path: Path, name: bytes, value: bytes) -> None:
    buffer = ctypes.create_string_buffer(value)
    result = LIBC.setxattr(os.fsencode(path), name, buffer, len(value), 0, 0)
    if result != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(path))


def restore_literal_sidecars(archive: Path, destination: Path) -> None:
    """Materialize ._ payloads that macOS bsdtar intentionally consumes/skips."""
    with tarfile.open(archive, "r:") as tar:
        for member in tar:
            relative = member.name[2:] if member.name.startswith("./") else member.name
            if not member.isfile() or not Path(relative).name.startswith("._"):
                continue
            target = destination / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            stream = tar.extractfile(member)
            assert stream is not None
            target.write_bytes(stream.read())
            target.chmod(stat.S_IMODE(member.mode))
            mtime_ns = int(
                Decimal(member.pax_headers.get("mtime", str(member.mtime)))
                * 1_000_000_000
            )
            os.utime(target, ns=(mtime_ns, mtime_ns))

    # Materializing sidecars changes directory mtimes; restore them from archive.
    with tarfile.open(archive, "r:") as tar:
        directories = [member for member in tar if member.isdir()]
    for member in reversed(directories):
        relative = member.name[2:] if member.name.startswith("./") else member.name
        target = destination if relative in ("", ".") else destination / relative
        mtime_ns = int(
            Decimal(member.pax_headers.get("mtime", str(member.mtime)))
            * 1_000_000_000
        )
        os.utime(target, ns=(mtime_ns, mtime_ns))


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="mountbridge-backup-fixture-") as temporary:
        root = Path(temporary)
        source = root / "source"
        source.mkdir()
        (source / "empty-dir").mkdir()
        payload = b"ordinary payload\x00with bytes\n"
        unicode_payload = "данные-東京\n".encode()
        sidecar_payload = b"literal AppleDouble sidecar bytes\x00\xff"
        ordinary = source / "ordinary.bin"
        ordinary.write_bytes(payload)
        (source / "имя-東京.txt").write_bytes(unicode_payload)
        (source / "._literal-sidecar").write_bytes(sidecar_payload)

        resource_fork = b"resource-fork\x00payload\xff" * 17
        custom_xattr = b"custom\x00attribute\xff" * 11
        set_xattr(ordinary, b"com.apple.ResourceFork", resource_fork)
        set_xattr(ordinary, b"com.example.mountbridge", custom_xattr)

        reporter = backup.Reporter(root / "local.log", root / "destination.log")
        try:
            manifest = root / "manifest.jsonl"
            main_paths = root / "main.paths0"
            sidecar_paths = root / "sidecar.paths0"
            summary = backup.make_manifest(
                source,
                root / "manifest.jsonl.partial",
                manifest,
                root / "main.paths0.partial",
                main_paths,
                root / "sidecar.paths0.partial",
                sidecar_paths,
                4096,
                reporter,
            )
            archive = root / "fixture.pax.tar"
            archive_summary = backup.create_archive(
                source,
                main_paths,
                sidecar_paths,
                summary["xattr_unavailable_eperm_sidecar_count"],
                root / "fixture.pax.tar.partial",
                archive,
                root / "bsdtar.stderr.log",
                reporter,
            )
            verified = backup.verify_archive(archive, manifest, reporter)

            restored = root / "restored"
            restored.mkdir()
            subprocess_result = subprocess.run(
                [
                    backup.BSDTAR,
                    "-x",
                    "--no-mac-metadata",
                    "--xattrs",
                    "--acls",
                    "--fflags",
                    "-p",
                    "-f",
                    str(archive),
                    "-C",
                    str(restored),
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
                env={**os.environ, "COPYFILE_DISABLE": "1"},
            )
            assert subprocess_result.returncode == 0, subprocess_result.stderr.decode(
                "utf-8", "replace"
            )
            restore_literal_sidecars(archive, restored)
            restored_manifest = root / "restored-manifest.jsonl"
            restored_summary = backup.make_manifest(
                restored,
                root / "restored-manifest.jsonl.partial",
                restored_manifest,
                root / "restored-main.paths0.partial",
                root / "restored-main.paths0",
                root / "restored-sidecar.paths0.partial",
                root / "restored-sidecar.paths0",
                4096,
                reporter,
            )
        finally:
            reporter.close()

        expected_files = {
            "./ordinary.bin": payload,
            "./имя-東京.txt": unicode_payload,
            "./._literal-sidecar": sidecar_payload,
        }
        with tarfile.open(archive, "r:") as tar:
            members = {member.name: member for member in tar}
            for name, expected_payload in expected_files.items():
                member = members[name]
                stream = tar.extractfile(member)
                assert stream is not None
                actual_payload = stream.read()
                assert actual_payload == expected_payload
            ordinary_member = members["./ordinary.bin"]
            for xattr_name, expected_value in (
                ("com.apple.ResourceFork", resource_fork),
                ("com.example.mountbridge", custom_xattr),
            ):
                encoded = ordinary_member.pax_headers["LIBARCHIVE.xattr." + xattr_name]
                padded = encoded + "=" * (-len(encoded) % 4)
                actual_value = base64.b64decode(padded, validate=True)
                assert actual_value == expected_value
                assert hashlib.sha256(actual_value).digest() == hashlib.sha256(
                    expected_value
                ).digest()

        assert summary["counts"]["file"] == 3
        assert summary["counts"]["directory"] == 2
        assert verified["verified_entries"] == 5
        assert verified["verified_file_bytes"] == sum(map(len, expected_files.values()))
        assert archive_summary["archive_bytes"] == archive.stat().st_size
        assert manifest.read_bytes() == restored_manifest.read_bytes()
        assert summary["counts"] == restored_summary["counts"]
        assert backup.sanitize_volume_slug("My Drive / 2026") == "My-Drive-2026"
        assert backup.sanitize_volume_slug("   ") == "volume"
        assert backup.sanitize_volume_slug("../escape") == "escape"
        print("PASS: PAX payloads, Unicode, empty directory, literal ._ sidecar, and xattr bytes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
