#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# MountBridge hardened installer for the privileged NTFS helper LaunchDaemon.
# Rejects symlinks/special files in NTFSPayload, installs atomically as root:wheel,
# supports both bundled and system-installed FUSE-T, and removes stale root backups.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES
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
for parent in "$helper_parent" /Library/LaunchDaemons; do
  test -d "$parent" && test ! -L "$parent" && test -O "$parent" || exit 1
  mode=$(/usr/bin/stat -f %Lp "$parent")
  if (( (8#$mode & 022) != 0 )); then
    echo "Unsafe permissions on $parent." >&2
    exit 1
  fi
done
test ! -L "$destination"
test ! -L "$plist"

check_mounts() {
  "$installer" check-idle
}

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
  /bin/rm -f "$install_lock/mb-installer"
  /bin/rmdir "$install_lock"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

stage=$(/usr/bin/mktemp -d /Library/PrivilegedHelperTools/mountbridge-stage.XXXXXX)
/usr/sbin/chown root:wheel "$stage"
/bin/chmod 700 "$stage"

installer="$install_lock/mb-installer"
# The build pins this exact signed utility in both wrappers before signing the app.
# Copy to a private, root-owned directory and verify there before executing anything.
installer_src="$resources/../MacOS/mb-installer"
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
check_mounts
"$installer" stage "$resources" "$stage"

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
# Match the socket peer to the exact signed executable in the new payload.
ready=0
for ((attempt=0; attempt<50; ++attempt)); do
  if "$installer" health /var/run/local.mountbridge/control.sock \
    "$destination/MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper" 2>/dev/null; then
    ready=1
    break
  fi
  /bin/sleep 0.2
done
if [ "$ready" != 1 ]; then
  echo "MountBridge could not verify the newly installed service." >&2
  exit 1
fi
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
