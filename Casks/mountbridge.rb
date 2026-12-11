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
    First launch (ad-hoc build on macOS 15+):
      Verify the downloaded DMG against SHA256SUMS.txt from the GitHub release before
      clearing quarantine:
        shasum -a 256 -c SHA256SUMS.txt
      Then, if macOS Gatekeeper blocks the first launch, open System Settings →
      Privacy & Security → Open Anyway, or run:
        xattr -dr com.apple.quarantine /Applications/MountBridge.app

    Works immediately out of the box:
      Safe multi-partition ejection, sleep auto-eject & wake remount,
      .DS_Store / ._* cleanup, external disk formatting (including NTFS),
      filesystem verification/repair, cross-disk file rescue, and read-only NTFS.

    NTFS write access:
      • macOS 15.4+: Requires a Developer ID signed build with Apple's
        com.apple.developer.fskit.fsmodule entitlement to activate the embedded
        pure-GPLv3+ MountBridgeNTFS.appex extension in System Settings → General →
        Login Items & Extensions → File System Extensions.
      • macOS 14+ (private local build): Build from source with --bundle-local-fuset
        and install FUSE-T separately (brew install --cask fuse-t; third-party
        non-commercial license).

    If you install the privileged NTFS helper service, grant Full Disk Access to
    "/Library/PrivilegedHelperTools/local.mountbridge/MountBridge NTFS.app" in:
      System Settings → Privacy & Security → Full Disk Access
  EOS
end
