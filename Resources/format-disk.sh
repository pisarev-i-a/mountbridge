#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# MountBridge: verified external disk NTFS formatter.
# Re-validates device safety, live IOKit media session, and raw-device TCC access
# BEFORE touching a single byte on disk and again immediately before mkntfs.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export LANG="en_US.UTF-8"
export LC_ALL="en_US.UTF-8"
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES
umask 022

AUTH_UID=""
if [ "${1:-}" = "--authorize-helper" ]; then
  if [ "$#" -ne 8 ]; then
    echo "Usage: format-disk.sh --authorize-helper UID WHOLE LABEL SCHEME EXPECTED_SIZE EXPECTED_MEDIA_NAME EXPECTED_SESSION" >&2
    exit 2
  fi
  AUTH_UID="$2"
  WHOLE="$3"
  LABEL="$4"
  SCHEME="$5"
  EXPECTED_SIZE="$6"
  EXPECTED_MEDIA_NAME="$7"
  EXPECTED_SESSION="$8"
  MKNTFS=""
  PREFLIGHT=""
else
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
fi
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

if [ "$TEST_MODE" = 1 ]; then
  STAGE_BIN="$(/usr/bin/mktemp -d /private/tmp/mountbridge-fmtbin.XXXXXX)"
  if [ -z "$AUTH_UID" ]; then
    for tool in "$MKNTFS" "$PREFLIGHT"; do
      test -f "$tool" && test -x "$tool" && test ! -L "$tool" || exit 1
    done
  fi
else
  STAGE_BIN="$(/usr/bin/mktemp -d /var/run/mountbridge-fmtbin.XXXXXX)"
  /bin/chmod 700 "$STAGE_BIN"
  /usr/sbin/chown root:wheel "$STAGE_BIN"
  if [ -z "$AUTH_UID" ]; then
    # Arguments may refer to the installed service or the bundle. Never execute
    # these paths directly. Use both tools from the same verified app snapshot.
    for name in mkntfs ntfs-preflight; do
      tool="$MKNTFS"
      if [ "$name" = ntfs-preflight ]; then tool="$PREFLIGHT"; fi
      if [ "$tool" != "$HELPER_BIN/$name" ] && [ "$tool" != "$RESOURCES/NTFSPayload/bin/$name" ]; then
        echo "Untrusted formatting tool path." >&2
        exit 1
      fi
    done
  fi
fi

installer="$STAGE_BIN/mb-installer"
# The build pins this exact signed utility in both wrappers before signing the app.
# Copy to a private, root-owned directory and verify there before executing anything.
installer_src="$RESOURCES/../MacOS/mb-installer"
test -f "$installer_src" && test ! -L "$installer_src" || exit 1
/bin/cp -PX "$installer_src" "$installer"
test -f "$installer" && test ! -L "$installer" || exit 1
/bin/chmod 700 "$installer"
checksum=$(/usr/bin/openssl dgst -sha256 -r "$installer")
if [ "${checksum%% *}" != "@MB_INSTALLER_SHA256@" ]; then
  echo "The MountBridge setup utility has changed. Reinstall the app." >&2
  exit 1
fi
/usr/bin/codesign --verify --strict --all-architectures "$installer"

if [ -n "$AUTH_UID" ]; then
  AUTH_DIR="/var/run/local.mountbridge/format-auth"
  if [ "$TEST_MODE" = 1 ] && [ -n "${MOUNTBRIDGE_FORMAT_AUTH_DIR:-}" ]; then
    AUTH_DIR="$MOUNTBRIDGE_FORMAT_AUTH_DIR"
  fi
  "$installer" authorize-format "$WHOLE" "$LABEL" "$SCHEME" "$EXPECTED_SIZE" "$EXPECTED_MEDIA_NAME" "$EXPECTED_SESSION" "$TEST_MODE" "authorize" "$AUTH_UID" "$AUTH_DIR"
  exit 0
fi

if [ "$TEST_MODE" != 1 ]; then
  /bin/mkdir -m 700 "$STAGE_BIN/payload"
  "$installer" stage "$RESOURCES" "$STAGE_BIN/payload"
  MKNTFS="$STAGE_BIN/payload/bin/mkntfs"
  PREFLIGHT="$STAGE_BIN/payload/bin/ntfs-preflight"
fi

verify_device() {
  "$installer" format-check "$WHOLE" "$LABEL" "$SCHEME" "$EXPECTED_SIZE" "$EXPECTED_MEDIA_NAME" "$EXPECTED_SESSION" "$TEST_MODE" "$1"
}

unmount_apfs_containers() {
  local containers container
  containers="$(verify_device containers)"
  for container in $containers; do
    [[ "$container" =~ ^disk[0-9]+$ ]] || exit 1
    /usr/sbin/diskutil unmountDisk "/dev/$container"
  done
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
PART_INFO="$(verify_device partition)"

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
