# SPDX-License-Identifier: GPL-3.0-or-later
# Homebrew Cask template for MountBridge releases.

cask "mountbridge" do
  version "1.0.0"
  sha256 "73dbf77098e71bcdc345879ac594da1599c793ad6f2f940dd1726507cd2db0f1"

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
    This cask installs the stable MountBridge 1.0.0 release. It supports
    macOS read-only NTFS access and does not include the local NFSv3 server.

    MountBridge 1.1.0 adds built-in NTFS write support. For that version,
    install the matching official release in /Applications and open Set Up NTFS.
    Approve the helper installation and grant Full Disk Access if macOS asks.

    Safely eject managed volumes before updating or removing MountBridge.
    After a fresh install of 1.1.0, use Enable Write on the volume card or
    configure automatic mounting in Settings.
  EOS
end
