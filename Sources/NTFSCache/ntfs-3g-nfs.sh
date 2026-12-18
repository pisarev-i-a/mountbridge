#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Run mb-nfs under mb-guard. Only the optional legacy build uses FUSE-T.
# - Adds FUSE-T's noattrcache so go-nfsv4 stays O(1) across thousands of folders.
# - Locates go-nfsv4 either bundled next to this wrapper ($dir/go-nfsv4) or in
#   the system FUSE-T installation (/Library/Application Support/fuse-t/bin/go-nfsv4).
# - Writable mounts enable lib/libmbcache.dylib with MB_CACHE_MODE=safe by default
#   (honest fsync/F_FULLFSYNC + sequence-ordered flush). MB_CACHE_MODE=fast is
#   strictly opt-in via environment. Read-only mounts and MOUNTBRIDGE_NO_CACHE=1
#   bypass the write cache.
# Arguments as for ntfs-3g: DEVICE MOUNTPOINT -o OPTIONS

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

is_safe_exec() { [ -f "$1" ] && [ -x "$1" ] && [ ! -L "$1" ]; }

here=$(cd "$(dirname "$0")" && pwd -P) || exit 1
real="$here/ntfs-3g-nfs.bin"
if is_safe_exec "$here/mb-nfs"; then
  real="$here/mb-nfs"
  is_safe_exec "$here/mb-guard" || exit 127
fi
is_safe_exec "$real" || { echo "NTFS driver not found" >&2; exit 127; }
cache="$here/../lib/libmbcache.dylib"
launch="$here/mb-guard"
is_safe_exec "$launch" || launch="$here/mb-foreground"
is_safe_exec "$launch" || launch=""

allowed_local="$here/go-nfsv4"
allowed_system="/Library/Application Support/fuse-t/bin/go-nfsv4"
case "${FUSE_NFSSRV_PATH:-}" in
  "$allowed_local"|"$allowed_system")
    if ! is_safe_exec "$FUSE_NFSSRV_PATH"; then
      FUSE_NFSSRV_PATH=""
    fi
    ;;
  *)
    FUSE_NFSSRV_PATH=""
    ;;
esac

if [ -z "$FUSE_NFSSRV_PATH" ]; then
  if is_safe_exec "$allowed_local"; then
    FUSE_NFSSRV_PATH="$allowed_local"
  elif is_safe_exec "$allowed_system"; then
    FUSE_NFSSRV_PATH="$allowed_system"
  fi
fi

if [ -n "$FUSE_NFSSRV_PATH" ]; then
  export FUSE_NFSSRV_PATH
else
  unset FUSE_NFSSRV_PATH
fi

if [ "$real" = "$here/mb-nfs" ]; then
  # Stable NFS writes and COMMIT must never use deferred fsync.
  MB_CACHE_MODE=safe
  export MB_CACHE_MODE
  unset FUSE_NFSSRV_PATH
elif [ "$#" -eq 4 ] && [ "$3" = "-o" ]; then
  case ",$4," in *,noattrcache,*) options="$4";; *) options="$4,noattrcache";; esac
  set -- "$1" "$2" -o "$options"
fi

start() { if [ -n "$launch" ]; then exec "$launch" "$@"; fi; exec "$@"; }

case ",$4," in *,ro,*|*,rdonly,*) start "$real" "$@";; esac
if [ -n "$MOUNTBRIDGE_NO_CACHE" ]; then start "$real" "$@"; fi

cache_mode="safe"
if [ "$MB_CACHE_MODE" = "fast" ]; then
  cache_mode="fast"
fi

if [ "$real" = "$here/mb-nfs" ]; then
  # mb-nfs links mbcache directly (-DMBCACHE_DIRECT_LINK) so Hardened Runtime never strips caching.
  if [ -n "$launch" ]; then
    exec "$launch" --env MB_CACHE_DEVICE="$1" --env MB_CACHE_MODE="$cache_mode" "$real" "$@"
  fi
  MB_CACHE_DEVICE="$1" MB_CACHE_MODE="$cache_mode" exec "$real" "$@"
elif [ -f "$cache" ] && [ ! -L "$cache" ]; then
  if [ -n "$launch" ]; then
    exec "$launch" --env DYLD_INSERT_LIBRARIES="$cache" --env MB_CACHE_DEVICE="$1" --env MB_CACHE_MODE="$cache_mode" "$real" "$@"
  fi
  DYLD_INSERT_LIBRARIES="$cache" MB_CACHE_DEVICE="$1" MB_CACHE_MODE="$cache_mode" exec "$real" "$@"
else
  if [ -n "$launch" ]; then
    exec "$launch" --env MB_CACHE_DEVICE="$1" --env MB_CACHE_MODE="$cache_mode" "$real" "$@"
  fi
  MB_CACHE_DEVICE="$1" MB_CACHE_MODE="$cache_mode" exec "$real" "$@"
fi
