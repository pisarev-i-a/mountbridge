# SPDX-License-Identifier: GPL-3.0-or-later
# Homebrew Cask template for MountBridge releases.

cask "mountbridge" do
  version "1.1.1"
  sha256 "b234ff3ed8d982dd89711afc4416e0da5f67ff5f3660c111c967f2e93dc21d0a"

  url "https://github.com/pisarev-i-a/mountbridge/releases/download/v#{version}/MountBridge-#{version}-macOS-universal.dmg"
  name "MountBridge"
  desc "Safe external disk manager, NTFS preflight/formatter, and ejection guard for macOS"
  homepage "https://github.com/pisarev-i-a/mountbridge"

  depends_on macos: ">= :sonoma"

  app "MountBridge.app"

  uninstall quit:      [
              "io.github.mountbridge.app",
              "local.mountbridge.app",
            ],
            launchctl: [
              "io.github.mountbridge.helper",
              "io.github.mountbridge.ntfs",
              "local.mountbridge.ntfs",
            ],
            delete:    [
              "/Library/LaunchDaemons/io.github.mountbridge.helper.plist",
              "/Library/LaunchDaemons/io.github.mountbridge.ntfs.plist",
              "/Library/LaunchDaemons/local.mountbridge.ntfs.plist",
              "/Library/PrivilegedHelperTools/local.mountbridge",
            ]

  zap trash:  [
        "~/Library/Application Support/MountBridge",
        "~/Library/Caches/io.github.mountbridge.app",
        "~/Library/Caches/local.mountbridge.app",
        "~/Library/Logs/MountBridge",
        "~/Library/Preferences/io.github.mountbridge.app.plist",
        "~/Library/Preferences/local.mountbridge.app.plist",
      ],
      delete: [
        "/Library/Logs/MountBridge",
        "/var/db/local.mountbridge",
        "/var/run/local.mountbridge",
      ]

  caveats <<~EOS
    MountBridge #{version} includes the built-in local NTFS read/write engine
    (MountBridge NFS · NTFS-3G) with direct-linked Safe write caching.

    After installing into /Applications, open MountBridge and run Set Up NTFS
    to install or update the privileged helper (protocol 10). If macOS asks for
    Full Disk Access, use Copy Path -> Open Full Disk Access -> "+" -> Shift+Cmd+G
    to enable MountBridge NTFS.app (one permission covers both NTFS mounting and
    NTFS formatting).

    Safely eject managed volumes before updating or uninstalling MountBridge.
    Automatic mounting is off on a fresh install; use Enable Write on the volume
    card or configure automatic mounting in Settings.
  EOS
end
