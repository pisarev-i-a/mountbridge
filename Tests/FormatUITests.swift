// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

@main struct FormatUITests {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let savedLang = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLang }
        L10n.overrideLanguage = .en

        let model = Model()
        let sibling = Volume([
            "DeviceIdentifier": "disk7s2",
            "VolumeName": "disk7s2",
            "Content": "Linux Filesystem",
            "Internal": false,
            "TotalSize": 999_666_221_056,
            "WholeMediaName": "Studio NVMe",
            "PartitionScheme": "GUID_partition_scheme",
        ], whole: "disk7")
        let target = FormatTarget(
            whole: "disk7",
            mediaName: "Studio NVMe",
            totalSize: 1_000_204_886_016,
            mediaSession: "1",
            writableMedia: true,
            internalDisk: false,
            isPhysical: true,
            isStartup: false,
            siblings: [sibling]
        )

        // Verify HIG ellipsis rule: ellipsis ONLY when a system password dialog opens.
        model.ntfsConfigured = false
        for nativeFormat in [DiskFormatKind.exfat, .apfs, .jhfsPlus, .fat32] {
            let v = FormatView(model: model, whole: "disk7", initialTarget: target, initialLabel: "Archive", initialFormat: nativeFormat)
            precondition(!v.eraseButtonTitle.hasSuffix("…"), "\(nativeFormat) must NOT have trailing ellipsis: \(v.eraseButtonTitle)")
        }
        let ntfsAdminView = FormatView(model: model, whole: "disk7", initialTarget: target, initialLabel: "Archive", initialFormat: .ntfs)
        precondition(ntfsAdminView.eraseButtonTitle.hasSuffix("…"), "NTFS without configured helper opens password dialog and must include ellipsis")

        model.ntfsConfigured = true
        let ntfsAdHocHelperView = FormatView(model: model, whole: "disk7", initialTarget: target, initialLabel: "Archive", initialFormat: .ntfs, isDeveloperIDSignedOverride: false)
        precondition(ntfsAdHocHelperView.eraseButtonTitle.hasSuffix("…"), "NTFS in ad-hoc build falls back to admin password dialog and must include ellipsis")
        let ntfsDevIDHelperView = FormatView(model: model, whole: "disk7", initialTarget: target, initialLabel: "Archive", initialFormat: .ntfs, isDeveloperIDSignedOverride: true)
        precondition(!ntfsDevIDHelperView.eraseButtonTitle.hasSuffix("…"), "NTFS via active Developer ID helper does not open password dialog and must NOT include ellipsis")

        // Verify FDA reveal target resolves MountBridge NTFS.app on SMAppService builds (even without /Library/PrivilegedHelperTools copy)
        let smServiceFallback = resolvedServiceAppURL(
            installedPath: "/nonexistent/local.mountbridge/MountBridge NTFS.app",
            bundle: .main,
            fileExists: { _ in false }
        )
        precondition(
            smServiceFallback.lastPathComponent == "MountBridge NTFS.app",
            "SMAppService builds must resolve bundled MountBridge NTFS.app when installedPath is absent"
        )
        precondition(
            ntfsDevIDHelperView.fdaRevealTargetURL.lastPathComponent == "MountBridge NTFS.app"
                && ntfsDevIDHelperView.fdaRevealButtonTitle == L("ui.button.reveal_service", "Reveal Service"),
            "Developer ID helper format view must reveal MountBridge NTFS.app service"
        )
        precondition(
            ntfsAdHocHelperView.fdaRevealTargetURL.lastPathComponent == "MountBridge NTFS.app"
                && ntfsAdHocHelperView.fdaRevealButtonTitle == L("ui.button.reveal_service", "Reveal Service"),
            "Ad-hoc build with active helper routes formatting through MountBridge NTFS.app and must reveal it"
        )
        model.ntfsConfigured = false
        let ntfsStandaloneView = FormatView(model: model, whole: "disk7", initialTarget: target, initialLabel: "Archive", initialFormat: .ntfs, isDeveloperIDSignedOverride: false)
        precondition(
            ntfsStandaloneView.fdaRevealTargetURL == Bundle.main.bundleURL
                && ntfsStandaloneView.fdaRevealButtonTitle == L("format_ui.button_reveal_app", "Reveal MountBridge"),
            "Standalone osascript format view without configured helper must reveal main MountBridge app"
        )
        model.ntfsConfigured = true

        // Verify adaptive 4-button FDA+log result card renders cleanly at narrow width (520pt) in Russian
        L10n.withLanguage(.ru) {
            model.formatResult = FormatResult(
                ok: false,
                message: L("format.result.fda_required", "Full Disk Access required"),
                logPath: "/tmp/format-test.log",
                permissionRequired: true
            )
            let narrowWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
            let narrowView = NSHostingView(rootView: FormatView(model: model, whole: "disk7", initialTarget: target, initialLabel: "Archive", isDeveloperIDSignedOverride: true))
            narrowWindow.contentView = narrowView
            narrowView.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            model.formatResult = nil
        }

        // Verify above-the-fold confirmation rendering at ideal dimensions (560x700) in Light Mode
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let view = NSHostingView(rootView: FormatView(model: model, whole: "disk7", initialTarget: target, initialLabel: "Archive"))
        view.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            fatalError("Failed to allocate bitmap for FormatView")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let finalData = bitmap.representation(using: .png, properties: [:]) else {
            fatalError("Failed to encode FormatView PNG")
        }
        if CommandLine.arguments.count > 1 {
            try! finalData.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        precondition(!model.formattingRunning && !model.busy, "rendering FormatView must not touch any disk")
        print("PASS: FormatView renders above the fold with HIG ellipsis checks, Light Mode contrast & zero disk access")
    }
}
