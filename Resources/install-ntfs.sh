#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# MountBridge hardened installer for the privileged NTFS helper LaunchDaemon.
# Rejects symlinks/special files in NTFSPayload, installs atomically as root:wheel,
# supports both bundled and system-installed FUSE-T, and removes stale root backups.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
umask 022

if [ "$(/usr/bin/id -u)" -ne 0 ]; then
  echo "Administrator privileges are required to install the NTFS helper service." >&2
  exit 1
fi

QUIET_UI=0
if [ "${1:-}" = "--quiet-ui" ]; then
  QUIET_UI=1
fi

resources="$(cd "$(dirname "$0")" && pwd -P)"
payload_src="$resources/NTFSPayload"
helper_parent=/Library/PrivilegedHelperTools
destination=/Library/PrivilegedHelperTools/local.mountbridge
plist=/Library/LaunchDaemons/local.mountbridge.ntfs.plist
system_fuse_t="/Library/Application Support/fuse-t/bin/go-nfsv4"

if [ ! -d "$payload_src" ] || [ -L "$payload_src" ]; then
  echo "NTFSPayload directory is missing or is a symbolic link." >&2
  exit 1
fi
test ! -L "$helper_parent"
if [ ! -d "$helper_parent" ]; then
  /bin/mkdir -p "$helper_parent"
  /usr/sbin/chown root:wheel "$helper_parent"
  /bin/chmod 755 "$helper_parent"
fi
test ! -L "$destination"
test ! -L "$plist"

check_mounts() {
  local current
  current=$(/sbin/mount) || return 1
  if [[ "$current" == *" on /Volumes/MountBridge-"* ]]; then
    echo 'Please safely eject all MountBridge NTFS volumes first, then retry setup.' >&2
    return 1
  fi
}
check_mounts

# Basic non-symlink sanity check on source payload before dir_fd + O_NOFOLLOW staging.
if [ -L "$payload_src" ] || [ ! -d "$payload_src" ]; then
  echo "Rejected NTFSPayload: missing or symbolic link." >&2
  exit 1
fi

stage=""
plist_tmp=""
install_lock=/var/run/local.mountbridge.install.lock
if ! /bin/mkdir -m 700 "$install_lock"; then
  echo 'Another MountBridge installation is active. If setup was interrupted, restart before retrying.' >&2
  exit 1
fi
backup=""
rollback=0
was_running=0
new_payload=0
new_plist=0
starting=0
label=system/local.mountbridge.ntfs
cleanup() {
  local status=$?
  trap - EXIT
  set +e
  if [ "$rollback" = 1 ]; then
    echo 'MountBridge setup failed. Restoring the previous installation.' >&2
    if [ "$starting" = 1 ] && /bin/launchctl print "$label" >/dev/null 2>&1; then
      /bin/launchctl bootout "$label" || echo 'Could not stop the new service.' >&2
    fi
    if [ "$new_plist" = 1 ]; then
      if [ -f "$backup/daemon.plist" ]; then
        /bin/mv -f "$backup/daemon.plist" "$plist" || echo 'Could not restore the previous plist.' >&2
      else
        /bin/rm -f "$plist"
      fi
    fi
    if [ "$new_payload" = 1 ] && [ -d "$destination" ]; then
      /bin/mv "$destination" "$backup/failed"
    fi
    if [ -d "$backup/previous" ] && [ ! -e "$destination" ]; then
      /bin/mv "$backup/previous" "$destination"
    fi
    if [ "$was_running" = 1 ] && ! /bin/launchctl print "$label" >/dev/null 2>&1; then
      /bin/launchctl bootstrap system "$plist" || echo 'Could not restart the previous service.' >&2
    fi
    if [ -d "$backup/previous" ] || { [ "$new_plist" = 1 ] && [ -f "$backup/daemon.plist" ]; }; then
      echo "Manual recovery required. Previous files retained in $backup" >&2
      backup=""
    fi
  fi
  if [ -n "$backup" ]; then /bin/rm -rf "$backup"; fi
  if [ -n "$plist_tmp" ]; then /bin/rm -f "$plist_tmp"; fi
  if [ -n "$stage" ]; then /bin/rm -rf "$stage"; fi
  /bin/rmdir "$install_lock"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

stage=$(/usr/bin/mktemp -d /Library/PrivilegedHelperTools/mountbridge-stage.XXXXXX)
/usr/sbin/chown root:wheel "$stage"
/bin/chmod 700 "$stage"

# Traverse NTFSPayload strictly via dir_fd + O_NOFOLLOW with an explicit allowlist,
# verify SHA-256 of EVERY copied file against parent CodeResources (sealed by Mach-O
# CSSLOT_RESOURCEDIR), and verify strict codesign (+ Developer ID OIDs/Team ID) on
# EVERY staged Mach-O inside the root-owned staging directory.
/usr/bin/python3 -I - "$resources" "$stage" <<'PY'
from __future__ import annotations
import hashlib, os, plistlib, re, shutil, stat, struct, subprocess, sys

resources_dir, dst_root = sys.argv[1:3]

MACHO_MAGICS = {
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64
    b"\xfe\xed\xfa\xcf",  # MH_CIGAM_64
    b"\xce\xfa\xed\xfe",  # MH_MAGIC
    b"\xfe\xed\xfa\xce",  # MH_CIGAM
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC
    b"\xbe\xba\xfe\xca",  # FAT_CIGAM
    b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
    b"\xbf\xba\xfe\xca",  # FAT_CIGAM_64
}

ALLOWED_TOP_FILES = {"MountBridgeHelper", "version.txt"}
ALLOWED_TOP_DIRS = {"MountBridge NTFS.app", "bin", "lib", "share", "MountBridgeNTFS.appex"}
ALLOWED_BIN_FILES = {
    "ntfs-preflight",
    "ntfs-replay",
    "ntfs-undo",
    "mkntfs",
    "mb-guard",
    "mb-nfs",
    "mb-foreground",
    "ntfs-3g-nfs",
    "ntfs-3g-nfs.bin",
    "go-nfsv4",
}
ALLOWED_LIB_FILES = {"libmbcache.dylib", "libfuse-t-1.2.7.dylib"}
ALLOWED_SCRIPT_BIN_FILES = {"ntfs-3g-nfs"}
REQUIRED_PAYLOAD_FILES = {
    "MountBridgeHelper",
    "MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper",
    "bin/ntfs-preflight",
    "bin/ntfs-replay",
    "bin/ntfs-undo",
    "bin/mkntfs",
    "bin/mb-guard",
    "bin/mb-foreground",
    "bin/ntfs-3g-nfs",
    "lib/libmbcache.dylib",
}
LPROJ_RE = re.compile(r"^[A-Za-z0-9_-]+\.lproj$")
SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
TEAM_ID_RE = re.compile(r"^[A-Za-z0-9]{10}$")


def is_allowed_entry(rel_parts: tuple[str, ...], is_dir: bool) -> bool:
    if not rel_parts:
        return False
    top = rel_parts[0]
    if len(rel_parts) == 1:
        return (top in ALLOWED_TOP_DIRS) if is_dir else (top in ALLOWED_TOP_FILES)

    if top == "bin":
        return len(rel_parts) == 2 and (not is_dir) and (rel_parts[1] in ALLOWED_BIN_FILES)

    if top == "lib":
        return len(rel_parts) == 2 and (not is_dir) and (rel_parts[1] in ALLOWED_LIB_FILES)

    if top == "MountBridge NTFS.app":
        sub = rel_parts[1:]
        if is_dir:
            if sub in (("Contents",), ("Contents", "MacOS"), ("Contents", "Resources"), ("Contents", "_CodeSignature")):
                return True
            if len(sub) == 3 and sub[:2] == ("Contents", "Resources") and LPROJ_RE.match(sub[2]):
                return True
            return False
        if sub in (
            ("Contents", "Info.plist"),
            ("Contents", "MacOS", "MountBridgeHelper"),
            ("Contents", "_CodeSignature", "CodeResources"),
            ("Contents", "Resources", "MountBridge.icns"),
        ):
            return True
        if len(sub) == 4 and sub[:2] == ("Contents", "Resources") and LPROJ_RE.match(sub[2]) and sub[3] == "Localizable.strings":
            return True
        return False

    if top == "MountBridgeNTFS.appex":
        sub = rel_parts[1:]
        if is_dir:
            if sub in (("Contents",), ("Contents", "MacOS"), ("Contents", "Resources"), ("Contents", "_CodeSignature")):
                return True
            return False
        if sub in (
            ("Contents", "Info.plist"),
            ("Contents", "MacOS", "MountBridgeNTFS"),
            ("Contents", "_CodeSignature", "CodeResources"),
        ):
            return True
        if len(sub) == 3 and sub[:2] == ("Contents", "Resources") and SAFE_NAME_RE.match(sub[2]):
            return True
        return False

    if top == "share":
        if len(rel_parts) > 5:
            return False
        return all(SAFE_NAME_RE.match(part) for part in rel_parts[1:])

    return False


def write_all(fd: int, data: bytes) -> None:
    view = memoryview(data)
    written = 0
    while written < len(view):
        n = os.write(fd, view[written:])
        if n <= 0:
            raise OSError("short write")
        written += n


def copy_file_from_dfd(src_dfd: int, name: str, dst_path: str, mode: int, max_bytes: int = 128 * 1024 * 1024) -> tuple[bytes, bool]:
    in_fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=src_dfd)
    try:
        in_st = os.fstat(in_fd)
        if not stat.S_ISREG(in_st.st_mode):
            sys.exit(f"Invalid file type while reading NTFSPayload entry: {name}")
        if in_st.st_size < 0 or in_st.st_size > max_bytes:
            sys.exit(f"File size out of bounds while reading NTFSPayload entry: {name}")
        out_fd = os.open(dst_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        digest = hashlib.sha256()
        head = b""
        total = 0
        try:
            while True:
                chunk = os.read(in_fd, 1024 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > max_bytes:
                    sys.exit(f"File exceeded maximum size while copying: {name}")
                if len(head) < 4:
                    head += chunk[: 4 - len(head)]
                digest.update(chunk)
                write_all(out_fd, chunk)
            os.fchown(out_fd, 0, 0)
            os.fchmod(out_fd, mode)
        finally:
            os.close(out_fd)
        return digest.digest(), (head in MACHO_MAGICS)
    finally:
        os.close(in_fd)


def extract_resdir_sha256_all_slices(macho_path: str) -> list[bytes]:
    with open(macho_path, "rb") as handle:
        data = handle.read()
    if len(data) < 32:
        sys.exit("Parent app executable is truncated")
    magic_be = struct.unpack_from(">I", data, 0)[0]
    slices = []
    if magic_be == 0xCAFEBABE:
        nfat = struct.unpack_from(">I", data, 4)[0]
        if nfat == 0 or nfat > 16:
            sys.exit("Invalid FAT Mach-O slice count")
        for i in range(nfat):
            _, _, offset, size, _ = struct.unpack_from(">IIIII", data, 8 + i * 20)
            slices.append(memoryview(data)[offset : offset + size])
    elif magic_be == 0xCAFEBABF:
        nfat = struct.unpack_from(">I", data, 4)[0]
        if nfat == 0 or nfat > 16:
            sys.exit("Invalid FAT64 Mach-O slice count")
        for i in range(nfat):
            _, _, offset, size, _, _ = struct.unpack_from(">IIQQII", data, 8 + i * 32)
            slices.append(memoryview(data)[offset : offset + size])
    else:
        slices.append(memoryview(data))

    digests: list[bytes] = []
    for sl in slices:
        if len(sl) < 32:
            sys.exit("Truncated Mach-O slice")
        m_le = struct.unpack_from("<I", sl, 0)[0]
        if m_le == 0xFEEDFACF:
            ncmds = struct.unpack_from("<I", sl, 16)[0]
            pos = 32
        elif m_le == 0xFEEDFACE:
            ncmds = struct.unpack_from("<I", sl, 16)[0]
            pos = 28
        else:
            sys.exit(f"Unsupported Mach-O magic: {m_le:#x}")
        sig_off = sig_sz = 0
        for _ in range(ncmds):
            if pos + 8 > len(sl):
                sys.exit("Truncated Mach-O load commands")
            cmd, cmdsize = struct.unpack_from("<II", sl, pos)
            if cmdsize < 8 or pos + cmdsize > len(sl):
                sys.exit("Malformed Mach-O load command size")
            if cmd == 0x1D:
                sig_off, sig_sz = struct.unpack_from("<II", sl, pos + 8)
                break
            pos += cmdsize
        if not sig_sz or sig_off + sig_sz > len(sl):
            sys.exit("Parent app executable missing LC_CODE_SIGNATURE")
        sb = sl[sig_off : sig_off + sig_sz]
        sb_magic, _, count = struct.unpack_from(">III", sb, 0)
        if sb_magic != 0xFADE0CC0 or count > 64:
            sys.exit("Invalid LC_CODE_SIGNATURE superblob")
        found = None
        for idx in range(count):
            slot_type, blob_off = struct.unpack_from(">II", sb, 12 + idx * 8)
            if slot_type == 0 or (0x1000 <= slot_type < 0x1005):
                cd = sb[blob_off:]
                if len(cd) < 40:
                    continue
                cd_magic, _, _, _, hash_off, _, n_special, _ = struct.unpack_from(">IIIIIIII", cd, 0)
                if cd_magic == 0xFADE0C02:
                    hash_size = cd[36]
                    hash_type = cd[37]
                    if hash_type == 2 and hash_size == 32 and n_special >= 3:
                        slot_off = hash_off - 3 * hash_size
                        if 40 <= slot_off and slot_off + hash_size <= len(cd):
                            found = bytes(cd[slot_off : slot_off + hash_size])
                            break
        if not found or found == b"\x00" * 32:
            sys.exit("Parent app CodeDirectory missing non-zero SHA-256 CSSLOT_RESOURCEDIR")
        digests.append(found)
    return digests


def developer_id_team(path: str) -> str:
    proc = subprocess.run(
        ["/usr/bin/codesign", "-dvv", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if proc.returncode != 0:
        return ""
    team = ""
    has_devid_authority = False
    is_adhoc = False
    for line in proc.stdout.splitlines():
        if line.startswith("Signature=adhoc"):
            is_adhoc = True
        elif line.startswith("Authority=Developer ID Application:"):
            has_devid_authority = True
        elif line.startswith("TeamIdentifier="):
            tid = line.split("=", 1)[1].strip()
            if tid not in ("", "not set"):
                team = tid
    if is_adhoc or not has_devid_authority or not TEAM_ID_RE.match(team):
        return ""
    return team


def verify_codesign(path, *, deep=False, ignore_resources=False, requirement=None):
    cmd = ["/usr/bin/codesign", "--verify", "--strict"]
    if deep:
        cmd.append("--deep")
    if ignore_resources:
        cmd.append("--ignore-resources")
    if requirement:
        cmd.extend(["-R", requirement])
    cmd.append(path)
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if proc.returncode != 0:
        sys.exit(f"codesign verification failed for {path}: {proc.stdout.strip()}")


# Verify root-owned staging directory before writing anything.
st_dst = os.lstat(dst_root)
if not stat.S_ISDIR(st_dst.st_mode) or st_dst.st_uid != 0:
    sys.exit("Staging directory is not a root-owned directory")

contents_dir = os.path.dirname(resources_dir)
app_dir = os.path.dirname(contents_dir)
in_app_bundle = (
    os.path.basename(resources_dir) == "Resources"
    and os.path.basename(contents_dir) == "Contents"
    and app_dir.endswith(".app")
)

contents_fd = -1
resources_fd = -1
payload_fd = -1
copied_hashes: dict[str, bytes] = {}
staged_machos: list[tuple[str, str]] = []

try:
    if in_app_bundle:
        contents_fd = os.open(contents_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        resources_fd = os.open("Resources", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=contents_fd)
    else:
        resources_fd = os.open(resources_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    payload_fd = os.open("NTFSPayload", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=resources_fd)

    def copy_tree(src_dfd: int, dst_dir: str, rel_parts: tuple[str, ...] = ()) -> None:
        for entry in sorted(os.listdir(src_dfd)):
            if entry in ("", ".", "..") or "/" in entry or "\x00" in entry:
                sys.exit(f"Rejected unsafe filename in NTFSPayload: {entry!r}")
            st = os.stat(entry, dir_fd=src_dfd, follow_symlinks=False)
            child_parts = rel_parts + (entry,)
            rel_key = "/".join(child_parts)
            dst_path = os.path.join(dst_dir, entry)

            if stat.S_ISLNK(st.st_mode):
                sys.exit(f"Rejected symbolic link in NTFSPayload: {rel_key}")
            if stat.S_ISDIR(st.st_mode):
                if not is_allowed_entry(child_parts, is_dir=True):
                    sys.exit(f"Rejected unexpected directory in NTFSPayload: {rel_key}")
                child_dfd = os.open(entry, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=src_dfd)
                try:
                    os.mkdir(dst_path, 0o755)
                    os.chown(dst_path, 0, 0)
                    os.chmod(dst_path, 0o755)
                    copy_tree(child_dfd, dst_path, child_parts)
                finally:
                    os.close(child_dfd)
            elif stat.S_ISREG(st.st_mode):
                if not is_allowed_entry(child_parts, is_dir=False):
                    sys.exit(f"Rejected unexpected file in NTFSPayload: {rel_key}")
                exec_allowed = child_parts[0] != "share" and (
                    child_parts[0] in ("bin", "lib")
                    or rel_key == "MountBridgeHelper"
                    or (len(child_parts) >= 4 and child_parts[1:3] == ("Contents", "MacOS"))
                )
                mode = 0o755 if (exec_allowed and (st.st_mode & 0o111)) else 0o644
                digest, is_macho = copy_file_from_dfd(src_dfd, entry, dst_path, mode)
                copied_hashes[rel_key] = digest
                if is_macho:
                    staged_machos.append((rel_key, dst_path))
                elif child_parts[0] == "bin" and child_parts[1] not in ALLOWED_SCRIPT_BIN_FILES:
                    sys.exit(f"Expected Mach-O binary in NTFSPayload/{rel_key}")
                elif child_parts[0] == "lib":
                    sys.exit(f"Expected Mach-O dynamic library in NTFSPayload/{rel_key}")
            else:
                sys.exit(f"Rejected special file in NTFSPayload: {rel_key}")

    copy_tree(payload_fd, dst_root)

    if ("bin/mb-nfs" in copied_hashes) == ("bin/ntfs-3g-nfs.bin" in copied_hashes):
        sys.exit("Expected exactly one NTFS bridge executable in the payload")
    missing_required = sorted(req for req in REQUIRED_PAYLOAD_FILES if req not in copied_hashes)
    if missing_required:
        sys.exit(f"Missing required files in NTFSPayload: {missing_required}")

    # Verify parent MountBridge.app CodeResources via dir_fd + O_NOFOLLOW whenever present
    # (mandatory when running from inside a .app/Contents/Resources bundle).
    parent_team_id = ""
    code_resources_data = None
    if contents_fd >= 0:
        verify_app = os.path.join(dst_root, ".verify-app")
        try:
            verify_contents = os.path.join(verify_app, "Contents")
            verify_macos = os.path.join(verify_contents, "MacOS")
            verify_cs = os.path.join(verify_contents, "_CodeSignature")
            for dpath in (verify_app, verify_contents, verify_macos, verify_cs):
                os.mkdir(dpath, 0o700)
                os.chown(dpath, 0, 0)

            cs_fd = os.open("_CodeSignature", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=contents_fd)
            try:
                cr_dst = os.path.join(verify_cs, "CodeResources")
                cr_sha, _ = copy_file_from_dfd(cs_fd, "CodeResources", cr_dst, 0o644, max_bytes=8 * 1024 * 1024)
            finally:
                os.close(cs_fd)

            macos_fd = os.open("MacOS", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=contents_fd)
            try:
                exec_dst = os.path.join(verify_macos, "MountBridge")
                copy_file_from_dfd(macos_fd, "MountBridge", exec_dst, 0o755)
            finally:
                os.close(macos_fd)

            copy_file_from_dfd(contents_fd, "Info.plist", os.path.join(verify_contents, "Info.plist"), 0o644, max_bytes=4 * 1024 * 1024)

            verify_codesign(verify_app, ignore_resources=True)
            slice_digests = extract_resdir_sha256_all_slices(exec_dst)
            if not all(d == cr_sha for d in slice_digests):
                sys.exit("Parent MountBridge.app CodeResources SHA-256 does not match signed CodeDirectory")

            parent_team_id = developer_id_team(verify_app)
            if parent_team_id:
                parent_req = (
                    "anchor apple generic"
                    " and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */"
                    " and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */"
                    f' and certificate leaf[subject.OU] = "{parent_team_id}"'
                )
                verify_codesign(verify_app, ignore_resources=True, requirement=parent_req)

            with open(cr_dst, "rb") as cr_handle:
                code_resources_data = plistlib.loads(cr_handle.read())
        finally:
            if os.path.exists(verify_app):
                shutil.rmtree(verify_app)

    if code_resources_data is not None:
        files2 = code_resources_data.get("files2")
        if not isinstance(files2, dict):
            sys.exit("Parent CodeResources is missing files2 dictionary")
        for rel_key, actual_sha in sorted(copied_hashes.items()):
            cr_key = f"Resources/NTFSPayload/{rel_key}"
            entry = files2.get(cr_key)
            if isinstance(entry, bytes):
                expected_sha = entry
            elif isinstance(entry, dict) and isinstance(entry.get("hash2"), bytes):
                expected_sha = entry["hash2"]
            else:
                sys.exit(f"Copied file is not sealed in parent CodeResources: {cr_key}")
            if len(expected_sha) != 32 or expected_sha != actual_sha:
                sys.exit(f"SHA-256 mismatch against parent CodeResources for {cr_key}")

    helper_app_staged = os.path.join(dst_root, "MountBridge NTFS.app")
    helper_team_id = developer_id_team(helper_app_staged)
    if parent_team_id and helper_team_id != parent_team_id:
        sys.exit(f"Developer ID TeamIdentifier mismatch between parent app ({parent_team_id}) and helper app ({helper_team_id!r})")
    required_team_id = parent_team_id or helper_team_id
    devid_requirement = None
    if required_team_id:
        devid_requirement = (
            "anchor apple generic"
            " and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */"
            " and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */"
            f' and certificate leaf[subject.OU] = "{required_team_id}"'
        )

    # Verify strict codesign on EVERY staged Mach-O and nested bundle inside root-owned $stage.
    verify_codesign(helper_app_staged, deep=True, requirement=devid_requirement)
    appex_staged = os.path.join(dst_root, "MountBridgeNTFS.appex")
    if os.path.isdir(appex_staged):
        verify_codesign(appex_staged, deep=True, requirement=devid_requirement)

    for rel_key, staged_path in staged_machos:
        if rel_key.startswith("MountBridge NTFS.app/") or rel_key.startswith("MountBridgeNTFS.appex/"):
            continue
        verify_codesign(staged_path, requirement=devid_requirement)
finally:
    for fd in (payload_fd, resources_fd, contents_fd):
        if fd >= 0:
            os.close(fd)
PY

/usr/sbin/chown -hR root:wheel "$stage"
/bin/chmod -R go-w "$stage"
/bin/chmod 755 "$stage"
[ -d "$stage/bin" ] && /bin/chmod 755 "$stage/bin"
[ -d "$stage/lib" ] && /bin/chmod 755 "$stage/lib"
[ -f "$stage/MountBridgeHelper" ] && /bin/chmod 755 "$stage/MountBridgeHelper"

# Detect bundled vs. system FUSE-T from the verified root-owned staging directory.
fuse_t_mode="none"
if [ -x "$stage/bin/mb-nfs" ] && [ ! -L "$stage/bin/mb-nfs" ]; then
  fuse_t_mode="open"
elif [ -f "$stage/bin/go-nfsv4" ] && [ -x "$stage/bin/go-nfsv4" ] && [ ! -L "$stage/bin/go-nfsv4" ]; then
  fuse_t_mode="bundled"
elif [ -f "$system_fuse_t" ] && [ -x "$system_fuse_t" ] && [ ! -L "$system_fuse_t" ]; then
  fuse_t_mode="system"
fi

# Atomic LaunchDaemon plist write (temp file -> chown/chmod 644 -> atomic mv).
plist_tmp=$(/usr/bin/mktemp /Library/LaunchDaemons/local.mountbridge.ntfs.plist.XXXXXX)
/bin/cat > "$plist_tmp" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.mountbridge.ntfs</string>
<key>ProgramArguments</key><array><string>/Library/PrivilegedHelperTools/local.mountbridge/MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>30</integer>
<key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
/usr/sbin/chown root:wheel "$plist_tmp"
/bin/chmod 644 "$plist_tmp"
/usr/bin/plutil -lint "$plist_tmp" >/dev/null

# Do not disable a service registered by another installation mechanism.
for competing_label in io.github.mountbridge.ntfs io.github.mountbridge.helper; do
  if /bin/launchctl print "system/${competing_label}" >/dev/null 2>&1; then
    echo 'Disable the existing MountBridge background service before switching installers.' >&2
    exit 1
  fi
done
test ! -e "$destination" || test -d "$destination"
test ! -e "$plist" || test -f "$plist"
backup=$(/usr/bin/mktemp -d "$helper_parent/mountbridge-rollback.XXXXXX")
if [ -f "$plist" ]; then /bin/cp -p "$plist" "$backup/daemon.plist"; fi
if /bin/launchctl print "$label" >/dev/null 2>&1; then
  test -f "$backup/daemon.plist"
  was_running=1
fi
check_mounts
rollback=1
if [ "$was_running" = 1 ]; then /bin/launchctl bootout "$label"; fi
check_mounts
if [ -d "$destination" ]; then /bin/mv "$destination" "$backup/previous"; fi
new_payload=1
/bin/mv "$stage" "$destination"
stage=""
new_plist=1
/bin/mv -f "$plist_tmp" "$plist"
plist_tmp=""
starting=1
/bin/launchctl bootstrap system "$plist"

# A successful bootstrap can still be followed by an immediate crash.
# Confirm that the new daemon is actually accepting local connections.
/usr/bin/python3 -I - <<'HEALTH'
import socket, time
for attempt in range(50):
    try:
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(0.5)
            client.connect("/var/run/local.mountbridge/control.sock")
        break
    except OSError:
        time.sleep(0.2)
else:
    raise SystemExit("MountBridge service did not open its control socket.")
HEALTH
rollback=0

for old in "${destination}".backup-[0-9]*-[0-9]*; do
  if [ -d "$old" ] && [ ! -L "$old" ]; then
    /bin/rm -rf "$old"
  fi
done

# The setup wizard reads service status over IPC. Its authorization pipe
# may already be closed by the time the helper becomes available.
if [ "$QUIET_UI" = 1 ]; then exit 0; fi

case "$fuse_t_mode" in
  open)
    echo 'MountBridge NTFS service installed (built-in NFSv3 over a private Unix socket).'
    ;;
  bundled)
    echo 'NTFS write service installed (bundled FUSE-T). No kernel extension required.'
    ;;
  system)
    echo 'NTFS write service installed (system FUSE-T detected). No kernel extension required.'
    ;;
  *)
    echo 'NTFS helper service installed. Note: clean GPL open-source builds require a Developer ID signed FSKit extension (macOS 15.4+) or a private FUSE-T build for NTFS write access.'
    ;;
esac

# Open the installed app and the required privacy setting in the console user's
# session unless invoked from the in-app onboarding wizard (--quiet-ui).
if [ "$QUIET_UI" -eq 0 ]; then
  console_uid=$(/usr/bin/stat -f %u /dev/console)
  if [ "$console_uid" -ge 501 ]; then
    if [ -d /Applications/MountBridge.app ]; then
      /bin/launchctl asuser "$console_uid" /usr/bin/sudo -H -u "#$console_uid" /usr/bin/open /Applications/MountBridge.app --args --show || true
    fi
    /bin/launchctl asuser "$console_uid" /usr/bin/sudo -H -u "#$console_uid" /usr/bin/open -R "$destination/MountBridge NTFS.app" || true
    /bin/launchctl asuser "$console_uid" /usr/bin/sudo -H -u "#$console_uid" /usr/bin/open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles' || true
  fi
fi
