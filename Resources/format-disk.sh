#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# MountBridge 1.0.0: verified external disk NTFS formatter.
# Re-validates device safety, live IOKit media session, and raw-device TCC access
# BEFORE touching a single byte on disk and again immediately before mkntfs.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export LANG="en_US.UTF-8"
export LC_ALL="en_US.UTF-8"
umask 022

if [ "$#" -ne 8 ]; then
  echo "Usage: format-disk.sh WHOLE LABEL SCHEME EXPECTED_SIZE EXPECTED_MEDIA_NAME MKNTFS PREFLIGHT EXPECTED_SESSION" >&2
  exit 2
fi

WHOLE="$1"
LABEL="$2"
SCHEME="$3"
EXPECTED_SIZE="$4"
EXPECTED_MEDIA_NAME="$5"
MKNTFS="$6"
PREFLIGHT="$7"
EXPECTED_SESSION="$8"
TEST_MODE="${MOUNTBRIDGE_FORMAT_ALLOW_TEST_IMAGE:-0}"

if [ "$TEST_MODE" = "1" ]; then
  if [ "$(/usr/bin/id -u)" -eq 0 ]; then
    echo "Test mode is prohibited when running as root." >&2
    exit 1
  fi
else
  if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    echo "Administrator privileges are required to format a disk as NTFS." >&2
    exit 1
  fi
fi

RESOURCES="$(cd "$(dirname "$0")" && pwd -P)"
HELPER_BIN="/Library/PrivilegedHelperTools/local.mountbridge/bin"
STAGE_BIN=""
cleanup_stage_bin() {
  if [ -n "$STAGE_BIN" ] && [ -d "$STAGE_BIN" ]; then
    /bin/rm -rf "$STAGE_BIN"
  fi
}
trap cleanup_stage_bin EXIT

if [ "$TEST_MODE" != "1" ]; then
  STAGE_BIN="$(/usr/bin/mktemp -d /var/run/mountbridge-fmtbin.XXXXXX)"
  /bin/chmod 700 "$STAGE_BIN"
  /usr/sbin/chown root:wheel "$STAGE_BIN"
fi

validate_tool() {
  local tool="$1"
  local label="$2"
  if [ ! -f "$tool" ] || [ ! -x "$tool" ] || [ -L "$tool" ]; then
    echo "Required tool ${label} is missing or invalid: ${tool}" >&2
    exit 1
  fi
  if [ "$TEST_MODE" = "1" ]; then
    printf '%s\n' "$tool"
    return 0
  fi

  # In production mode require either:
  #   1) root-owned, non-group/world-writable binary in /Library/PrivilegedHelperTools/local.mountbridge/bin
  #      (preferred whenever installed and valid), OR
  #   2) traverse MountBridge.app strictly via dir_fd + O_NOFOLLOW, verify sealed CodeResources
  #      against the staged app executable's CSSLOT_RESOURCEDIR, capture Developer ID Team ID
  #      before staging, copy the binary into root-owned 0700 stage_bin (handling short writes),
  #      verify SHA-256 against CodeResources, and verify strict codesign + OIDs + identifier.
  local validated
  validated=$(/usr/bin/python3 -I - "$tool" "$label" "$RESOURCES" "$HELPER_BIN" "$STAGE_BIN" <<'PY'
from __future__ import annotations
import hashlib, os, plistlib, re, shutil, stat, struct, subprocess, sys

tool, label, resources_dir, helper_bin, stage_bin = sys.argv[1:6]

ALLOWED_TOOLS = {"mkntfs", "ntfs-preflight"}
TEAM_ID_RE = re.compile(r"^[A-Za-z0-9]{10}$")

if label not in ALLOWED_TOOLS:
    sys.exit(f"Unsupported formatting tool label: {label!r}")


def write_all(fd: int, data: bytes) -> None:
    view = memoryview(data)
    written = 0
    while written < len(view):
        n = os.write(fd, view[written:])
        if n <= 0:
            raise OSError("short write")
        written += n


def copy_file_from_dfd(src_dfd: int, name: str, dst_path: str, mode: int, max_bytes: int = 128 * 1024 * 1024) -> bytes:
    in_fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=src_dfd)
    try:
        in_st = os.fstat(in_fd)
        if not stat.S_ISREG(in_st.st_mode):
            sys.exit(f"Expected regular file for {name}")
        if in_st.st_size <= 0 or in_st.st_size > max_bytes:
            sys.exit(f"Unexpected file size for {name}: {in_st.st_size}")
        out_fd = os.open(dst_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        digest = hashlib.sha256()
        total = 0
        try:
            while True:
                chunk = os.read(in_fd, 262144)
                if not chunk:
                    break
                total += len(chunk)
                if total > max_bytes:
                    sys.exit(f"File exceeded size limit while copying {name}")
                digest.update(chunk)
                write_all(out_fd, chunk)
            os.fchown(out_fd, 0, 0)
            os.fchmod(out_fd, mode)
        finally:
            os.close(out_fd)
        return digest.digest()
    finally:
        os.close(in_fd)


def extract_resdir_sha256_all_slices(macho_path: str) -> list[bytes]:
    with open(macho_path, "rb") as handle:
        data = handle.read()
    if len(data) < 32:
        sys.exit("App executable is truncated")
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

    digests = []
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
            sys.exit("App executable missing LC_CODE_SIGNATURE")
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
            sys.exit("App CodeDirectory missing non-zero SHA-256 CSSLOT_RESOURCEDIR")
        digests.append(found)
    return digests


def is_safe_regular(path: str, require_root: bool) -> bool:
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode):
        return False
    if (st.st_mode & 0o111) == 0:
        return False
    if (st.st_mode & 0o022) != 0:
        return False
    if require_root and st.st_uid != 0:
        return False
    return True


def is_safe_dir(path: str, require_root: bool) -> bool:
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if not stat.S_ISDIR(st.st_mode):
        return False
    if (st.st_mode & 0o022) != 0:
        return False
    if require_root and st.st_uid != 0:
        return False
    return True


def verify_codesign(path: str, *, deep: bool = False, ignore_resources: bool = False, requirement=None) -> bool:
    cmd = ["/usr/bin/codesign", "--verify", "--strict"]
    if deep:
        cmd.append("--deep")
    if ignore_resources:
        cmd.append("--ignore-resources")
    if requirement:
        cmd.extend(["-R", requirement])
    cmd.append(path)
    proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return proc.returncode == 0


def developer_id_team(path: str) -> str:
    proc = subprocess.run(
        ["/usr/bin/codesign", "-dvv", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if proc.returncode != 0:
        return ""
    tid = ""
    has_devid_authority = False
    is_adhoc = False
    for line in proc.stdout.splitlines():
        if line.startswith("Signature=adhoc"):
            is_adhoc = True
        elif line.startswith("Authority=Developer ID Application:"):
            has_devid_authority = True
        elif line.startswith("TeamIdentifier="):
            raw = line.split("=", 1)[1].strip()
            if raw not in ("", "not set"):
                tid = raw
    if is_adhoc or not has_devid_authority or not TEAM_ID_RE.match(tid):
        return ""
    return tid


def helper_chain_valid(bin_path: str) -> bool:
    for d in (
        "/Library/PrivilegedHelperTools",
        "/Library/PrivilegedHelperTools/local.mountbridge",
        helper_bin,
    ):
        if not is_safe_dir(d, require_root=True):
            return False
    if not is_safe_regular(bin_path, require_root=True):
        return False
    tid = developer_id_team(bin_path)
    req = None
    if tid:
        req = (
            f'anchor apple generic and identifier "{label}"'
            " and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */"
            " and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */"
            f' and certificate leaf[subject.OU] = "{tid}"'
        )
    return verify_codesign(bin_path, requirement=req)


if os.path.basename(tool) != label:
    sys.exit(f"Invalid executable filename for {label}: {os.path.basename(tool)}")

if not is_safe_regular(tool, require_root=False):
    sys.exit(f"Tool {label} has unsafe permissions or is not a regular file: {tool}")

real_dir = os.path.realpath(os.path.dirname(tool))
real_tool = os.path.join(real_dir, os.path.basename(tool))
if os.path.realpath(tool) != real_tool:
    sys.exit(f"Tool {label} resolves through an untrusted symbolic link: {tool}")

helper_candidate = os.path.join(helper_bin, label)
if real_dir == helper_bin:
    if not helper_chain_valid(real_tool):
        sys.exit(f"Tool {label} in {helper_bin} is not root-owned, is writable, or failed codesign verification")
    print(real_tool)
    sys.exit(0)

allowed_bundle_dirs = {
    os.path.realpath(os.path.join(resources_dir, "NTFSPayload/bin")),
    "/Applications/MountBridge.app/Contents/Resources/NTFSPayload/bin",
}
if real_dir not in allowed_bundle_dirs:
    sys.exit(f"Rejected untrusted path for {label}: {real_dir}")

# Prefer the root-owned helper binary when already installed and valid.
if os.path.exists(helper_candidate) and helper_chain_valid(helper_candidate):
    print(helper_candidate)
    sys.exit(0)

# Verify enclosing .app bundle layout before opening dir_fd chain.
if not is_safe_dir(real_dir, require_root=False) or not is_safe_dir(os.path.dirname(real_dir), require_root=False):
    sys.exit(f"Directory for tool {label} is group- or world-writable: {real_dir}")

# Expected bundle layout: <App>.app/Contents/Resources/NTFSPayload/bin
contents_dir = os.path.dirname(os.path.dirname(os.path.dirname(real_dir)))
app_bundle = os.path.dirname(contents_dir)
if os.path.basename(contents_dir) != "Contents" or not app_bundle.endswith(".app") or not os.path.isdir(app_bundle):
    sys.exit(f"Tool {label} must reside inside a signed .app bundle or {helper_bin}: {real_tool}")

if not is_safe_dir(stage_bin, require_root=True):
    sys.exit("Root-owned staging directory is invalid")

staged_path = os.path.join(stage_bin, label)
verify_app = os.path.join(stage_bin, f".verify-{label}.app")

# Anchor EVERY read from the enclosing bundle on a single Contents dir_fd opened with
# O_DIRECTORY | O_NOFOLLOW to eliminate bundle-swap and symlink TOCTOU races.
contents_fd = os.open(contents_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    try:
        verify_contents = os.path.join(verify_app, "Contents")
        verify_macos = os.path.join(verify_contents, "MacOS")
        verify_cs = os.path.join(verify_contents, "_CodeSignature")
        for dpath in (verify_app, verify_contents, verify_macos, verify_cs):
            os.mkdir(dpath, 0o700)
            os.chown(dpath, 0, 0)

        macos_fd = os.open("MacOS", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=contents_fd)
        try:
            exec_dst = os.path.join(verify_macos, "MountBridge")
            copy_file_from_dfd(macos_fd, "MountBridge", exec_dst, 0o755)
        finally:
            os.close(macos_fd)

        copy_file_from_dfd(contents_fd, "Info.plist", os.path.join(verify_contents, "Info.plist"), 0o644, max_bytes=4 * 1024 * 1024)

        cs_fd = os.open("_CodeSignature", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=contents_fd)
        try:
            cr_dst = os.path.join(verify_cs, "CodeResources")
            cr_sha = copy_file_from_dfd(cs_fd, "CodeResources", cr_dst, 0o644, max_bytes=8 * 1024 * 1024)
        finally:
            os.close(cs_fd)

        if not verify_codesign(verify_app, ignore_resources=True):
            sys.exit(f"Enclosing application bundle failed code signature verification: {app_bundle}")

        slice_digests = extract_resdir_sha256_all_slices(exec_dst)
        if not all(d == cr_sha for d in slice_digests):
            sys.exit("Enclosing application CodeResources SHA-256 does not match signed CodeDirectory")

        # Capture app_tid from the verified root-owned skeleton BEFORE staging the tool.
        app_tid = developer_id_team(verify_app)
        if app_tid:
            app_req = (
                "anchor apple generic"
                " and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */"
                " and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */"
                f' and certificate leaf[subject.OU] = "{app_tid}"'
            )
            if not verify_codesign(verify_app, ignore_resources=True, requirement=app_req):
                sys.exit("Enclosing application bundle failed Developer ID requirement verification")

        with open(cr_dst, "rb") as cr_handle:
            cr_plist = plistlib.loads(cr_handle.read())
        files2 = cr_plist.get("files2")
        if not isinstance(files2, dict):
            sys.exit("Enclosing application CodeResources is missing files2")
        cr_key = f"Resources/NTFSPayload/bin/{label}"
        entry = files2.get(cr_key)
        if isinstance(entry, bytes):
            expected_tool_sha = entry
        elif isinstance(entry, dict) and isinstance(entry.get("hash2"), bytes):
            expected_tool_sha = entry["hash2"]
        else:
            sys.exit(f"Tool {label} is not sealed in enclosing application CodeResources")
        if len(expected_tool_sha) != 32:
            sys.exit(f"Invalid sealed hash2 length in CodeResources for {label}")

        # Traverse Resources/NTFSPayload/bin from the SAME contents_fd via O_DIRECTORY | O_NOFOLLOW.
        res_fd = os.open("Resources", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=contents_fd)
        try:
            payload_fd = os.open("NTFSPayload", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=res_fd)
            try:
                bin_fd = os.open("bin", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=payload_fd)
                try:
                    actual_tool_sha = copy_file_from_dfd(bin_fd, label, staged_path, 0o700)
                finally:
                    os.close(bin_fd)
            finally:
                os.close(payload_fd)
        finally:
            os.close(res_fd)

        if actual_tool_sha != expected_tool_sha:
            os.unlink(staged_path)
            sys.exit(f"Staged tool {label} SHA-256 does not match sealed CodeResources")

        tool_req = None
        if app_tid:
            tool_req = (
                f'anchor apple generic and identifier "{label}"'
                " and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */"
                " and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */"
                f' and certificate leaf[subject.OU] = "{app_tid}"'
            )
        if not verify_codesign(staged_path, requirement=tool_req):
            os.unlink(staged_path)
            sys.exit(f"Staged tool {label} failed code signature verification")
    finally:
        if os.path.exists(verify_app):
            shutil.rmtree(verify_app)
finally:
    os.close(contents_fd)

print(staged_path)
PY
  )
  printf '%s\n' "$validated"
}

MKNTFS="$(validate_tool "$MKNTFS" "mkntfs")"
PREFLIGHT="$(validate_tool "$PREFLIGHT" "ntfs-preflight")"

verify_device() {
  local check_rw="$1"
  /usr/bin/python3 -I - "$WHOLE" "$LABEL" "$SCHEME" "$EXPECTED_SIZE" "$EXPECTED_MEDIA_NAME" "$EXPECTED_SESSION" "$TEST_MODE" "$check_rw" <<'PY'
import errno, os, plistlib, re, subprocess, sys

whole, label, scheme, expected_size_s, expected_media, expected_session, test_mode, check_rw = sys.argv[1:9]

if not re.fullmatch(r'disk[0-9]+', whole):
    sys.exit(f"Invalid physical disk identifier: {whole}")
if scheme not in ("GPT", "MBRFormat"):
    sys.exit(f"Unsupported partition scheme: {scheme}")
if not expected_size_s.isdigit() or int(expected_size_s) <= 0:
    sys.exit("Invalid expected disk size")
expected_size = int(expected_size_s)

trimmed = label.strip()
if not trimmed or trimmed != label:
    sys.exit("Volume label cannot be empty or have leading/trailing whitespace")
if label.startswith("-"):
    sys.exit("NTFS volume label cannot start with '-'")
if label in (".", ".."):
    sys.exit("NTFS volume label cannot be '.' or '..'")
if len(label.encode('utf-16-le')) // 2 > 32:
    sys.exit("NTFS volume label exceeds 32 characters")
if any(ord(c) < 32 or ord(c) == 127 or c in r'\/:*?"<>|' for c in label):
    sys.exit("NTFS volume label contains forbidden characters")

info = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "info", "-plist", f"/dev/{whole}"]))
if info.get("Internal", True) is not False:
    sys.exit("Internal disks are protected from formatting")
if info.get("OSInternal", False) is True or info.get("OSInternalMedia", False) is True:
    sys.exit("System media is protected from formatting")
if info.get("WritableMedia", False) is not True:
    sys.exit("Media is write-protected")
if int(info.get("TotalSize", -1)) != expected_size:
    sys.exit(f"Disk size changed (expected {expected_size}, actual {info.get('TotalSize')})")

media_names = {v for v in (info.get("MediaName") or "", info.get("IORegistryEntryName") or "") if v}
if expected_media and expected_media not in media_names:
    sys.exit(f"Disk model changed (expected {expected_media!r}, actual {sorted(media_names)!r})")

# Fail-closed live IOKit IOMedia IORegistryEntryID check (prevents TOCTOU BSD-name / identical-model swap).
# Only non-root TEST_MODE=1 may omit EXPECTED_SESSION; non-empty session is always strictly verified.
if test_mode != "1" or expected_session:
    if not expected_session or not expected_session.isdigit() or int(expected_session) <= 0:
        sys.exit(f"A valid numeric media session identifier (EXPECTED_SESSION) is required: {expected_session!r}")
    ioreg_data = subprocess.check_output(["/usr/sbin/ioreg", "-r", "-c", "IOMedia", "-a", "-w", "0"])
    nodes = plistlib.loads(ioreg_data)
    def find_session(items):
        for item in items:
            if not isinstance(item, dict):
                continue
            if item.get("BSD Name") == whole and item.get("Whole") is True:
                return item.get("IORegistryEntryID")
            children = item.get("IORegistryEntryChildren")
            if isinstance(children, list):
                found = find_session(children)
                if found is not None:
                    return found
        return None
    live_session = find_session(nodes if isinstance(nodes, list) else [nodes])
    if live_session is None or str(live_session) != expected_session:
        sys.exit(f"Media session changed (expected {expected_session}, actual {live_session}) — possible disk swap")

vop = info.get("VirtualOrPhysical", "")
if test_mode == "1":
    if vop != "Virtual":
        sys.exit("Test mode only permits virtual disk images")
else:
    if vop != "Physical":
        sys.exit(f"Rejected non-physical media ({vop})")

if scheme == "MBRFormat" and expected_size > 2199023255552:
    sys.exit("MBR partition scheme does not support drives larger than 2 TB")

all_disks = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "list", "-plist"]))
for tree in all_disks.get("AllDisksAndPartitions", []):
    vols = tree.get("APFSVolumes") or tree.get("Partitions") or [tree]
    is_startup = False
    for v in vols:
        mp = v.get("MountPoint") or ""
        snaps = v.get("MountedSnapshots") or []
        if mp == "/" or mp.startswith("/System/") or any((s.get("SnapshotMountPoint") or "") == "/" for s in snaps):
            is_startup = True
            break
    if is_startup:
        stores = tree.get("APFSPhysicalStores") or [tree]
        for s in stores:
            dev = s.get("DeviceIdentifier") or ""
            if dev == whole or dev.startswith(whole + "s"):
                sys.exit("Startup boot disk detected — formatting is prohibited")
    if tree.get("DeviceIdentifier") == whole:
        for p in tree.get("Partitions") or []:
            mp = p.get("MountPoint") or ""
            if mp == "/" or mp.startswith("/System/"):
                sys.exit("System volume detected on target disk — formatting is prohibited")

# Probe raw device access strictly BEFORE any destructive erase or mkntfs write.
flags = (os.O_RDWR if check_rw == "1" else os.O_RDONLY) | os.O_NONBLOCK
try:
    fd = os.open(f"/dev/{whole}", flags)
    os.close(fd)
except OSError as exc:
    if exc.errno in (errno.EPERM, errno.EACCES):
        sys.exit(f"MOUNTBRIDGE_FORMAT_FDA_REQUIRED: direct access denied to /dev/{whole} ({exc.strerror}). Enable Full Disk Access for MountBridge.")
    if check_rw == "1":
        sys.exit(f"Device /dev/{whole} is not writable before formatting ({exc.strerror}).")
    if exc.errno != errno.EBUSY:
        sys.exit(f"Failed to open /dev/{whole} for verification: {exc.strerror}")
PY
}

unmount_apfs_containers() {
  /usr/bin/python3 -I - "$WHOLE" <<'PY'
from __future__ import annotations
import plistlib, re, subprocess, sys

whole = sys.argv[1]
all_disks = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "list", "-plist"]))
trees = all_disks.get("AllDisksAndPartitions", [])

protected = set()
for tree in trees:
    vols = tree.get("APFSVolumes") or tree.get("Partitions") or [tree]
    is_startup = False
    for v in vols:
        mp = v.get("MountPoint") or ""
        snaps = v.get("MountedSnapshots") or []
        if mp == "/" or mp.startswith("/System/") or any((s.get("SnapshotMountPoint") or "") == "/" for s in snaps):
            is_startup = True
            break
    if is_startup:
        cid = tree.get("DeviceIdentifier") or ""
        if cid:
            protected.add(cid)
        for s in tree.get("APFSPhysicalStores") or [tree]:
            dev = s.get("DeviceIdentifier") or ""
            m = re.match(r"^(disk[0-9]+)", dev)
            if m:
                protected.add(m.group(1))

for tree in trees:
    cid = tree.get("DeviceIdentifier") or ""
    if not re.fullmatch(r"disk[0-9]+", cid) or cid == whole or cid in protected:
        continue
    stores = tree.get("APFSPhysicalStores") or []
    backed_by_whole = any(
        (s.get("DeviceIdentifier") or "") == whole or (s.get("DeviceIdentifier") or "").startswith(whole + "s")
        for s in stores
    )
    if backed_by_whole:
        proc = subprocess.run(
            ["/usr/sbin/diskutil", "unmountDisk", f"/dev/{cid}"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if proc.returncode != 0:
            sys.exit(f"Failed to unmount synthesized APFS container /dev/{cid}: {proc.stdout.strip()}")
PY
}

# Step 1: Verify device identity + fail fast on EPERM before unmounting anything.
verify_device "0"

# Step 2: Ordinary non-destructive unmount (including any synthesized APFS container backed by WHOLE),
# then re-verify identity and FDA access via O_RDONLY before eraseDisk (tolerates idle APFS backing-store EBUSY).
# Strict O_RDWR verification runs after eraseDisk + staging unmount and immediately before mkntfs.
unmount_apfs_containers
/usr/sbin/diskutil unmountDisk "/dev/${WHOLE}"
verify_device "0"

echo "Safety and TCC checks passed: /dev/${WHOLE} (${EXPECTED_MEDIA_NAME}, ${EXPECTED_SIZE} bytes), scheme ${SCHEME}, label '${LABEL}'."

echo "Creating clean ${SCHEME} partition table on /dev/${WHOLE}..."
/usr/sbin/diskutil eraseDisk ExFAT "NTFSData" "${SCHEME}" "/dev/${WHOLE}"

# Unmount the temporary staged ExFAT partition cleanly before writing NTFS.
unmounted=0
for _ in 1 2 3 4 5 6 7 8; do
  if /usr/sbin/diskutil unmountDisk "/dev/${WHOLE}" >/dev/null 2>&1; then
    unmounted=1
    break
  fi
  /bin/sleep 0.5
done
if [ "$unmounted" -ne 1 ]; then
  echo "Failed to unmount temporary staging partition before writing NTFS." >&2
  exit 1
fi

# Inspect the newly created single data partition without Bash 3.2 heredoc-exit masking.
PART_INFO=$(/usr/bin/python3 -I - "${WHOLE}" "${TEST_MODE}" <<'PY'
import plistlib, re, subprocess, sys

whole, test_mode = sys.argv[1:3]
listing = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "list", "-plist", f"/dev/{whole}"]))
data_parts = []
for tree in listing.get("AllDisksAndPartitions", []):
    if tree.get("DeviceIdentifier") != whole:
        continue
    for p in tree.get("Partitions") or []:
        cid = p.get("DeviceIdentifier") or ""
        content = p.get("Content") or ""
        if content in ("EFI", "Apple_Boot", "Microsoft Reserved") or "Recovery" in content or "Reserved" in content:
            continue
        if re.fullmatch(rf'{re.escape(whole)}s[0-9]+', cid):
            data_parts.append(cid)

if len(data_parts) != 1:
    sys.exit(f"Expected exactly 1 data partition on {whole}, found: {data_parts}")

part = data_parts[0]
info = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "info", "-plist", f"/dev/{part}"]))
if info.get("ParentWholeDisk") != whole:
    sys.exit(f"Partition {part} does not belong to {whole}")
if info.get("Internal", True) is not False:
    sys.exit(f"Partition {part} belongs to an internal disk — formatting is prohibited")
if info.get("OSInternal", False) is True or info.get("OSInternalMedia", False) is True:
    sys.exit(f"Partition {part} belongs to system media — formatting is prohibited")
expected_vop = "Virtual" if test_mode == "1" else "Physical"
part_vop = info.get("VirtualOrPhysical")
if part_vop is not None and part_vop != expected_vop:
    sys.exit(f"Unexpected media type for partition {part}: {part_vop!r}")

bsize = int(info.get("DeviceBlockSize") or 512)
offset = int(info.get("PartitionMapPartitionOffset") or 0)
if bsize not in (512, 4096):
    sys.exit(f"Unsupported sector size: {bsize}")
if offset < 0 or offset % bsize != 0:
    sys.exit(f"Invalid partition offset: offset={offset}, bsize={bsize}")
print(f"{part} {bsize} {offset // bsize}")
PY
)

PART=""
BLOCK_SIZE=""
START_SECTOR=""
IFS=' ' read -r PART BLOCK_SIZE START_SECTOR <<< "$PART_INFO"
if [[ ! "$PART" =~ ^disk[0-9]+s[0-9]+$ ]] || [[ ! "$BLOCK_SIZE" =~ ^[0-9]+$ ]] || [[ ! "$START_SECTOR" =~ ^[0-9]+$ ]]; then
  echo "Invalid partition parameters after partitioning: '${PART_INFO}'" >&2
  exit 1
fi

# Step 3 (TOCTOU guard): Re-verify live IOKit IOMedia session, Internal==False, VirtualOrPhysical,
# startup-disk exclusion, and O_RDWR access IMMEDIATELY before invoking mkntfs.
verify_device "1"

echo "Formatting /dev/${PART} as NTFS (label '${LABEL}', UUID -U, sector ${BLOCK_SIZE}, start ${START_SECTOR})..."
# Omit -c so mkntfs uses 4096 for <= 16 TiB and auto-scales cleanly for > 16 TiB drives.
# Pass -U so NTFS gets a real $Volume $OBJECT_ID GUID (enables mb-guard recovery on MBR too).
"${MKNTFS}" -Q -U -L "${LABEL}" -s "${BLOCK_SIZE}" -p "${START_SECTOR}" -H 255 -S 63 "/dev/${PART}"

echo "Verifying NTFS volume cleanliness via ntfs-preflight..."
preflight_ok=0
for attempt in 1 2 3; do
  set +e
  "${PREFLIGHT}" --check-only "/dev/${PART}"
  pf_rc=$?
  set -e
  if [ "$pf_rc" -eq 0 ]; then
    preflight_ok=1
    break
  fi
  if [ "$pf_rc" -eq 20 ] && [ "$attempt" -lt 3 ]; then
    /usr/sbin/diskutil unmount "/dev/${PART}" >/dev/null 2>&1 || true
    /bin/sleep 0.5
    continue
  fi
  echo "ntfs-preflight verification failed with exit code ${pf_rc}." >&2
  exit "$pf_rc"
done
if [ "$preflight_ok" -ne 1 ]; then
  echo "ntfs-preflight verification did not succeed." >&2
  exit 1
fi

if [ -x /sbin/fstyp ]; then
  echo "fstyp: $(/sbin/fstyp "/dev/${PART}" || true)"
fi

# Silently refresh DiskArbitration metadata without flashing a Finder window.
if /usr/sbin/diskutil mount readOnly nobrowse "/dev/${PART}" >/dev/null 2>&1; then
  /usr/sbin/diskutil unmount "/dev/${PART}" >/dev/null 2>&1 || true
fi

echo "MOUNTBRIDGE_FORMAT_OK part=${PART} scheme=${SCHEME} label=${LABEL}"
