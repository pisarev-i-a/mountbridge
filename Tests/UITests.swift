// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import Carbon.HIToolbox

private func renderRetinaPNG<V: View>(
    _ rootView: V,
    size: NSSize,
    appearance: NSAppearance,
    scale: Int = 2,
    to path: String
) {
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.appearance = appearance

    let activeRoot = rootView.environment(\.controlActiveState, .active)
    let hosting = NSHostingView(rootView: activeRoot)
    hosting.frame = NSRect(origin: .zero, size: size)
    hosting.appearance = appearance
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
    hosting.layoutSubtreeIfNeeded()

    let pixelWidth = Int(size.width) * scale
    let pixelHeight = Int(size.height) * scale
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelWidth,
        pixelsHigh: pixelHeight,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to allocate 2x Retina bitmap for \(path)")
    }
    rep.size = size

    appearance.performAsCurrentDrawingAppearance {
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
    }

    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG for \(path)")
    }
    try! png.write(to: URL(fileURLWithPath: path))
}

private func intrinsicFittingHeight<V: View>(
    _ rootView: V,
    width: CGFloat,
    appearance: NSAppearance
) -> CGFloat {
    let hosting = NSHostingView(rootView: rootView.environment(\.controlActiveState, .active))
    hosting.appearance = appearance
    hosting.frame = NSRect(x: 0, y: 0, width: width, height: 100)
    hosting.layoutSubtreeIfNeeded()
    return ceil(hosting.fittingSize.height)
}

private func makeShowcaseModel() -> Model {
    let model = Model()
    model.setLanguage(.en)
    model.initialized = true
    model.loginEnabled = true
    model.login = "Enabled"
    model.auto = true
    model.ntfsReady = true
    model.ntfsConfigured = true
    model.ntfsPermissionRequired = false
    model.ntfsUpdateAvailable = false
    model.ntfsCacheMode = .safe
    model.ntfsBackendKind = NTFSBackendKind.fusetSystem
    model.usesLocalBridge = true
    model.ntfsStatus = L("ntfs.status.local_ready", "NTFS: local write bridge installed; access is checked per volume.")
    model.warning = false
    model.message = L("ui.status.drives_ready", "External drives detected. Open files or safely eject anytime.")

    func drive(
        id: String,
        whole: String,
        name: String,
        media: String,
        fs: String,
        totalBytes: Int64,
        usedFraction: Double
    ) -> Volume {
        let avail = Int64(Double(totalBytes) * (1.0 - usedFraction))
        return Volume([
            "DeviceIdentifier": id,
            "VolumeName": name,
            "WholeMediaName": media,
            "PartitionScheme": "GUID_partition_scheme",
            "FilesystemType": fs,
            "MountAccessKnown": true,
            "WritableVolume": true,
            "Internal": false,
            "MountPoint": "/Volumes/" + name,
            "TotalSize": NSNumber(value: totalBytes),
            "TotalCapacity": NSNumber(value: totalBytes),
            "AvailableSpace": NSNumber(value: avail),
            "VolumeUUID": "SHOWCASE-" + id,
        ], whole: whole)
    }

    model.volumes = [
        drive(
            id: "disk4s1",
            whole: "disk4",
            name: "Studio NVMe",
            media: "External NVMe SSD",
            fs: "ntfs",
            totalBytes: 1_000_000_000_000,
            usedFraction: 0.68
        ),
        drive(
            id: "disk5s1",
            whole: "disk5",
            name: "Media Archive",
            media: "External Desktop HDD",
            fs: "ntfs",
            totalBytes: 5_000_000_000_000,
            usedFraction: 0.34
        ),
        drive(
            id: "disk6s1",
            whole: "disk6",
            name: "Project SSD",
            media: "Portable USB-C SSD",
            fs: "apfs",
            totalBytes: 2_000_000_000_000,
            usedFraction: 0.48
        ),
    ]
    model.selectedWhole = "disk4"
    return model
}

@main struct UITests {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        // Snapshot UserDefaults state so UI tests leave the user's preferences untouched.
        let defaults = UserDefaults.standard
        let savedLang = L10n.overrideLanguage
        let savedAuto = defaults.object(forKey: "auto")
        let savedBlockers = defaults.object(forKey: "closeBlockers")
        let savedSleep = defaults.object(forKey: "ejectOnSleep")
        let savedJunk = defaults.object(forKey: cleanJunkBeforeEjectKey)
        let savedCache = defaults.object(forKey: NTFSCacheMode.userDefaultsKey)
        let savedTerminal = defaults.object(forKey: PreferredTerminal.userDefaultsKey)
        let savedProtected = defaults.stringArray(forKey: BlockerProtection.userDefaultsKey)
        let savedHotKey = defaults.object(forKey: "globalEjectHotKey")
        let savedMenuBarCount = defaults.object(forKey: "showMenuBarDriveCount")
        let savedExcluded = defaults.stringArray(forKey: "excludedFromEjectAllIDs")

        defer {
            L10n.overrideLanguage = savedLang
            if let savedAuto { defaults.set(savedAuto, forKey: "auto") } else { defaults.removeObject(forKey: "auto") }
            if let savedBlockers { defaults.set(savedBlockers, forKey: "closeBlockers") } else { defaults.removeObject(forKey: "closeBlockers") }
            if let savedSleep { defaults.set(savedSleep, forKey: "ejectOnSleep") } else { defaults.removeObject(forKey: "ejectOnSleep") }
            if let savedJunk { defaults.set(savedJunk, forKey: cleanJunkBeforeEjectKey) } else { defaults.removeObject(forKey: cleanJunkBeforeEjectKey) }
            if let savedCache { defaults.set(savedCache, forKey: NTFSCacheMode.userDefaultsKey) } else { defaults.removeObject(forKey: NTFSCacheMode.userDefaultsKey) }
            if let savedTerminal { defaults.set(savedTerminal, forKey: PreferredTerminal.userDefaultsKey) } else { defaults.removeObject(forKey: PreferredTerminal.userDefaultsKey) }
            if let savedProtected { defaults.set(savedProtected, forKey: BlockerProtection.userDefaultsKey) } else { defaults.removeObject(forKey: BlockerProtection.userDefaultsKey) }
            if let savedHotKey { defaults.set(savedHotKey, forKey: "globalEjectHotKey") } else { defaults.removeObject(forKey: "globalEjectHotKey") }
            if let savedMenuBarCount { defaults.set(savedMenuBarCount, forKey: "showMenuBarDriveCount") } else { defaults.removeObject(forKey: "showMenuBarDriveCount") }
            if let savedExcluded { defaults.set(savedExcluded, forKey: "excludedFromEjectAllIDs") } else { defaults.removeObject(forKey: "excludedFromEjectAllIDs") }
        }

        if let index = CommandLine.arguments.firstIndex(of: "--render-setup"), index + 1 < CommandLine.arguments.count {
            let output = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            try! FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let state = OnboardingEnvironmentSnapshot(
                fskitEmbedded: true, fuseTPath: nil, backendKind: NTFSBackendKind.localNFS,
                helperServiceStatus: .notRegistered, isDeveloperIDSigned: false,
                osSupportsFSKit: true, localBridgeReady: true, hasLocalDriverBinary: false,
                runningFromApplications: true
            )
            let preview = Model()
            preview.auto = false
            preview.ntfsBackendKind = NTFSBackendKind.localNFS
            for language in [AppLanguage.ru, .en] {
                preview.setLanguage(language)
                for step in 0...2 {
                    preview.ntfsReady = step == 2
                    preview.ntfsConfigured = step == 2
                    preview.ntfsStatus = L("ntfs.service.setup_required", "NTFS setup required")
                    renderRetinaPNG(
                        OnboardingView(model: preview, initialStep: step, previewSnapshot: state),
                        size: NSSize(width: 600, height: step == 2 ? 645 : 540), appearance: NSAppearance(named: .aqua)!,
                        scale: 2, to: output.appendingPathComponent("setup-\(language.rawValue)-\(step + 1).png").path
                    )
                }
            }
            return
        }

        // Showcase render mode: --render-showcase <output-dir>
        if let idx = CommandLine.arguments.firstIndex(of: "--render-showcase"),
           CommandLine.arguments.count > idx + 1 {
            let outDir = URL(fileURLWithPath: CommandLine.arguments[idx + 1], isDirectory: true)
            try! FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let showcaseModel = makeShowcaseModel()
            if CommandLine.arguments.contains("--ru") { showcaseModel.setLanguage(.ru) }
            showcaseModel.ntfsBackendKind = NTFSBackendKind.localNFS
            showcaseModel.ejectOnSleep = true
            showcaseModel.cleanJunkBeforeEject = true
            let showcaseSize = NSSize(width: 680, height: 600)
            if CommandLine.arguments.contains("--connection-loss") {
                showcaseModel.volumes[0].nfsUnavailable = true
                renderRetinaPNG(
                    MainView(model: showcaseModel), size: NSSize(width: 720, height: 660),
                    appearance: NSAppearance(named: .aqua)!, scale: 2,
                    to: outDir.appendingPathComponent("connection-loss.png").path
                )
                return
            }
            let darkPath = outDir.appendingPathComponent("ui-dark.png").path
            let lightPath = outDir.appendingPathComponent("ui-light.png").path
            renderRetinaPNG(
                MainView(model: showcaseModel),
                size: showcaseSize,
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 2,
                to: darkPath
            )
            renderRetinaPNG(
                MainView(model: showcaseModel),
                size: showcaseSize,
                appearance: NSAppearance(named: .aqua)!,
                scale: 2,
                to: lightPath
            )
            let popoverFittingHeight = min(
                MenuBarPopoverView.maxPopoverHeight,
                max(
                    320,
                    intrinsicFittingHeight(
                        MenuBarPopoverView(model: showcaseModel),
                        width: MenuBarPopoverView.popoverWidth,
                        appearance: NSAppearance(named: .darkAqua)!
                    )
                )
            )
            let popoverSize = NSSize(width: MenuBarPopoverView.popoverWidth, height: popoverFittingHeight)
            renderRetinaPNG(
                MenuBarPopoverView(model: showcaseModel),
                size: popoverSize,
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("menubar-dark.png").path
            )
            renderRetinaPNG(
                MenuBarPopoverView(model: showcaseModel),
                size: popoverSize,
                appearance: NSAppearance(named: .aqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("menubar-light.png").path
            )
            let sampleFormatTarget = FormatTarget(
                whole: "disk4",
                mediaName: "External NVMe SSD",
                totalSize: 1_000_000_000_000,
                mediaSession: "4314201618",
                writableMedia: true,
                internalDisk: false,
                isPhysical: true,
                isStartup: false,
                siblings: [showcaseModel.volumes[0]]
            )
            renderRetinaPNG(
                FormatView(
                    model: showcaseModel,
                    whole: "disk4",
                    initialTarget: sampleFormatTarget,
                    initialLabel: "MediaDrive",
                    initialFormat: .ntfs
                ),
                size: NSSize(width: 560, height: 700),
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("format-dark.png").path
            )
            renderRetinaPNG(
                FormatView(
                    model: showcaseModel,
                    whole: "disk4",
                    initialTarget: sampleFormatTarget,
                    initialLabel: "MediaDrive",
                    initialFormat: .ntfs
                ),
                size: NSSize(width: 560, height: 700),
                appearance: NSAppearance(named: .aqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("format-light.png").path
            )
            renderRetinaPNG(
                SettingsView(model: showcaseModel, initialTab: .ejection, showCloseButton: false),
                size: NSSize(width: 600, height: 600),
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("settings-dark.png").path
            )
            renderRetinaPNG(
                SettingsView(model: showcaseModel, initialTab: .ejection, showCloseButton: false),
                size: NSSize(width: 600, height: 600),
                appearance: NSAppearance(named: .aqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("settings-light.png").path
            )
            let readyEnv = OnboardingEnvironmentSnapshot(
                fskitEmbedded: true, fuseTPath: nil, backendKind: NTFSBackendKind.localNFS,
                helperServiceStatus: .enabled, isDeveloperIDSigned: false,
                osSupportsFSKit: true, localBridgeReady: true, hasLocalDriverBinary: false,
                runningFromApplications: true
            )
            renderRetinaPNG(
                OnboardingView(model: showcaseModel, initialStep: 0, previewSnapshot: readyEnv),
                size: NSSize(width: 600, height: 540),
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("onboarding-dark.png").path
            )
            renderRetinaPNG(
                OnboardingView(model: showcaseModel, initialStep: 0, previewSnapshot: readyEnv),
                size: NSSize(width: 600, height: 540),
                appearance: NSAppearance(named: .aqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("onboarding-light.png").path
            )
            renderRetinaPNG(
                HelpView(model: showcaseModel, initialTab: .guide, showCloseButton: false),
                size: NSSize(width: 640, height: 580),
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("help-dark.png").path
            )
            renderRetinaPNG(
                HelpView(model: showcaseModel, initialTab: .guide, showCloseButton: false),
                size: NSSize(width: 640, height: 580),
                appearance: NSAppearance(named: .aqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("help-light.png").path
            )
            renderRetinaPNG(
                AboutView(model: showcaseModel),
                size: NSSize(width: 460, height: 460),
                appearance: NSAppearance(named: .aqua)!,
                scale: 2,
                to: outDir.appendingPathComponent("about-light.png").path
            )
            print("PASS: Rendered 12 2x Retina showcase screenshots to \(outDir.path)")
            return
        }

        // 1. NotificationManager safety outside .app bundle
        precondition(!NotificationManager.isAvailable, "CLI test binary must not treat itself as .app bundle")
        NotificationManager.requestAuthorizationIfNeeded()
        NotificationManager.send(id: "test", title: "Test", body: "Must safely no-op outside .app bundle")

        // 2. EN / RU live localization switching
        let model = makeShowcaseModel()
        do {
            let feedback = Model()
            let drive = model.volumes[0]
            var stalled = drive
            stalled.nfsUnavailable = true
            let success = Reply(ok: true, message: "Ready")
            feedback.applyVolumes([drive])
            feedback.reportMountResult(success, identity: drive.identity)
            feedback.healthReports[drive.identity] = overview(drive, info: [:])
            feedback.applyVolumes([stalled])
            precondition(feedback.message.isEmpty && feedback.healthReports[drive.identity] == nil)
            precondition(stalled.mounted && stalled.accessKnown && !stalled.readOnly)
            precondition(stalled.accessLabel == "No Response" && stalled.connectionAdvice != nil)
            precondition(AppDelegate.menuDriveSubtitle(stalled).contains(stalled.accessLabel))
            let stalledOverview = overview(stalled, info: [:])
            precondition(stalledOverview.kind == .uncertain && stalledOverview.title.contains(stalled.accessLabel))
            precondition(writableAgain([stalled.identity: "test"], volumes: [stalled]).isEmpty)
            precondition(feedback.maintenancePresentation(stalled).button == "Drive Diagnostics…")
            feedback.setLanguage(.ru)
            precondition(stalled.accessLabel == "Нет ответа")
            precondition(feedback.maintenancePresentation(stalled).button == "Диагностика…")
            feedback.setLanguage(.en)
            feedback.applyVolumes([drive])
            precondition(feedback.volumes[0].accessLabel == "Read & Write")
            feedback.reportMountResult(success, identity: drive.identity, lifetime: 0)
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            precondition(feedback.message.isEmpty && !feedback.events.isEmpty)
            feedback.reportMountResult(success, identity: drive.identity, lifetime: 0)
            feedback.report("Ready", error: true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            precondition(feedback.message == "Ready" && feedback.warning)
            feedback.reportMountResult(Reply(ok: false, message: "Denied"), identity: drive.identity)
            feedback.diskDisappeared(drive.whole)
            precondition(feedback.message.isEmpty && !feedback.warning)
            feedback.updateInventoryNotice("Incomplete inventory")
            feedback.updateInventoryNotice(nil)
            precondition(feedback.message.isEmpty && !feedback.warning)
            feedback.updateInventoryNotice("Incomplete inventory")
            feedback.report("Other failure", error: true)
            feedback.updateInventoryNotice("Partial result")
            feedback.updateInventoryNotice(nil)
            precondition(feedback.message == "Other failure" && feedback.warning)
            let second = model.volumes[1]
            feedback.failedWriteNotes[drive.identity] = "Denied"
            feedback.reportMountResult(Reply(ok: false, message: "Denied"), identity: second.identity)
            feedback.clearHealedNotes([drive, second])
            precondition(feedback.warning && feedback.message == "Denied", "another volume owns this warning")
            var readOnly = drive
            readOnly.readOnly = true
            feedback.reportMountResult(success, identity: drive.identity, expectsWrite: true)
            feedback.applyVolumes([readOnly])
            precondition(feedback.message.isEmpty)
            feedback.reportMountResult(success, identity: drive.identity)
            feedback.applyVolumes([readOnly])
            precondition(feedback.message == success.message)
            print("PASS: localized NFS timeouts, recovery, banner expiry and warning ownership")
        }
        let v0 = model.languageVersion
        model.setLanguage(.en)
        precondition(model.languageVersion == v0 + 1, "languageVersion must increment on switch")
        precondition(L10n.resolvedLanguageCode == "en")
        precondition(model.volumes[0].accessLabel == "Read & Write", "expected English accessLabel")
        precondition(NTFSCacheMode.safe.displayName.contains("Safe"), "expected English cache label")
        precondition(model.ntfsStatusSummary.contains("NTFS: Ready"), "expected English NTFS status summary")

        model.setLanguage(.ru)
        precondition(model.languageVersion == v0 + 2, "languageVersion must increment on RU switch")
        precondition(L10n.resolvedLanguageCode == "ru")
        precondition(model.volumes[0].accessLabel == "Чтение и запись", "expected Russian accessLabel")
        precondition(NTFSCacheMode.safe.displayName.contains("Надёжный"), "expected Russian cache label")

        model.setLanguage(.en)

        let setupModel = Model()
        setupModel.applyServiceStatus(Reply(ok: false, message: "Update", protocolVersion: ntfsProtocolVersion - 1))
        precondition(setupModel.ntfsOutdated && !setupModel.ntfsConfigured && !setupModel.ntfsReady)
        setupModel.applyServiceStatus(Reply(ok: false, message: "Busy", uncertain: true))
        precondition(setupModel.ntfsOutdated && setupModel.ntfsStatus == "Update")
        setupModel.applyServiceStatus(Reply(ok: false, message: "Grant access", protocolVersion: ntfsProtocolVersion, permissionRequired: true))
        precondition(!setupModel.ntfsOutdated && setupModel.ntfsConfigured && setupModel.ntfsPermissionRequired)
        setupModel.applyServiceStatus(Reply(ok: true, message: "Ready", protocolVersion: ntfsProtocolVersion))
        precondition(setupModel.ntfsReady && !setupModel.ntfsPermissionRequired)
        print("PASS: setup distinguishes upgrade, temporary busy, denied access and ready")

        // 2b. Verify .lproj Localizable.strings bundles resolve EN & RU UI keys when Resources/ is present
        let cwdResources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
        if let enBundle = Bundle(path: cwdResources.appendingPathComponent("en.lproj").path),
           let ruBundle = Bundle(path: cwdResources.appendingPathComponent("ru.lproj").path) {
            precondition(enBundle.localizedString(forKey: "ui.button.open", value: "", table: nil) == "Open")
            precondition(ruBundle.localizedString(forKey: "ui.button.open", value: "", table: nil) == "Открыть")
            precondition(enBundle.localizedString(forKey: "ui.button.eject_all", value: "", table: nil) == "Eject All")
            precondition(ruBundle.localizedString(forKey: "ui.button.eject_all", value: "", table: nil) == "Извлечь все")
            precondition(enBundle.localizedString(forKey: "onboarding.step3.title", value: "", table: nil) == "Full Disk Access")
            precondition(ruBundle.localizedString(forKey: "onboarding.step3.title", value: "", table: nil) == "Полный доступ к диску")
            precondition(enBundle.localizedString(forKey: "settings.terminal.default_name", value: "", table: nil) == "Terminal")
            precondition(ruBundle.localizedString(forKey: "settings.terminal.default_name", value: "", table: nil) == "Терминал")
            precondition(!ruBundle.localizedString(forKey: "settings.ejection.bundle_id_invalid", value: "", table: nil).isEmpty)
            precondition(ruBundle.localizedString(forKey: "ui.msg.volume_event", value: "", table: nil).contains("«%@»"))
        }

        // 3. Per-disk busy locking & Eject All eligibility
        precondition(!model.busy && !model.isDiskBusy("disk4") && !model.isDiskBusy("disk5"))
        precondition(model.hasEjectableDrives)
        model.busyWholes.insert("disk4")
        precondition(model.isDiskBusy("disk4"), "disk4 must be busy")
        precondition(!model.isDiskBusy("disk5"), "disk5 must remain unblocked while disk4 is busy")
        precondition(model.busy, "computed aggregate busy must reflect active per-disk work")
        precondition(model.hasEjectableDrives, "other disks must remain ejectable")
        model.busyWholes.remove("disk4")
        precondition(!model.busy)

        // 4. Honest error when opening a volume during active ejection
        model.ejections["disk4"] = EjectCard(
            whole: "disk4",
            name: "Studio NVMe",
            message: "Safely ejecting…",
            running: true,
            warning: false
        )
        model.open(model.volumes[0])
        precondition(model.warning, "opening during ejection should flag warning")
        precondition(model.message.contains("Ejection is in progress"), "must report honest ejection-in-progress message, got: \(model.message)")
        model.ejections.removeValue(forKey: "disk4")

        // 5. Protected blocker apps & preferred terminal
        let testBundleID = "com.example.MountBridgeTestApp"
        model.addProtectedBundleID(testBundleID)
        precondition(model.protectedBundleIDs.contains(testBundleID), "custom bundle ID must persist")
        precondition(BlockerProtection.configuredBundleIDs().contains(testBundleID))
        model.removeProtectedBundleID("com.apple.finder")
        precondition(model.protectedBundleIDs.contains("com.apple.finder"), "Finder must remain always protected")
        model.removeProtectedBundleID(testBundleID)
        precondition(!model.protectedBundleIDs.contains(testBundleID), "custom bundle ID must be removable")

        let fallbackTerminal = PreferredTerminal.resolveURL(for: "com.nonexistent.terminal.id")
        precondition(fallbackTerminal.path == PreferredTerminal.fallbackTerminalPath)
        let autoTerminal = PreferredTerminal.resolveURL(for: PreferredTerminal.autoValue)
        precondition(FileManager.default.fileExists(atPath: autoTerminal.path))
        precondition(!PreferredTerminal.localizedDefaultTerminalName().isEmpty, "default Terminal name must be non-empty")
        precondition(SettingsView.resolvedAppDisplayName(for: "com.apple.finder") == "Finder", "Finder bundle ID resolves to friendly display name")
        precondition(SettingsView.resolvedAppDisplayName(for: "com.nonexistent.mountbridge.fakeapp") == nil, "unknown bundle ID returns nil display name")

        // Word-boundary status bar truncation with ellipsis
        let longStatus = "This is a long external drive status message that should wrap cleanly at a word boundary without chopping a word right in the middle"
        let truncated = AppDelegate.truncatedStatusMessage(longStatus, limit: 40)
        precondition(truncated.count <= 40 && truncated.hasSuffix("…") && !truncated.hasSuffix(" …"), "truncatedStatusMessage trims on word boundary with ellipsis")
        precondition(AppDelegate.truncatedStatusMessage("Short message", limit: 100) == "Short message", "short status message is unchanged")

        // 6. Diagnostics uses dynamic AppIdentity.version
        let diag = model.buildSanitizedDiagnostics()
        precondition(diag.contains("MountBridge \(AppIdentity.version)"), "diagnostics must use AppIdentity.version")
        precondition(!diag.contains("0.0.0"), "diagnostics must report valid AppIdentity.version")

        // 7. Offscreen rendering of MainView, OnboardingView (all 3 steps), and SettingsView (all 3 tabs)
        let tempDir = FileManager.default.temporaryDirectory
        let mainOut = CommandLine.arguments.count > 1
            ? CommandLine.arguments[1]
            : tempDir.appendingPathComponent("mountbridge-uitest-main.png").path

        renderRetinaPNG(
            MainView(model: model),
            size: NSSize(width: 720, height: 700),
            appearance: NSAppearance(named: .darkAqua)!,
            scale: 2,
            to: mainOut
        )

        let previewEnv = OnboardingEnvironmentSnapshot(
            fskitEmbedded: false,
            fuseTPath: nil,
            backendKind: NTFSBackendKind.none,
            helperServiceStatus: .notRegistered,
            isDeveloperIDSigned: false,
            osSupportsFSKit: false,
            localBridgeReady: false
        )
        let adHocFSKitEnv = OnboardingEnvironmentSnapshot(
            fskitEmbedded: true,
            fuseTPath: nil,
            backendKind: NTFSBackendKind.none,
            helperServiceStatus: .notRegistered,
            isDeveloperIDSigned: false,
            osSupportsFSKit: true,
            localBridgeReady: false
        )
        let macOS14DevIDEnv = OnboardingEnvironmentSnapshot(
            fskitEmbedded: true,
            fuseTPath: "/Library/Application Support/fuse-t/bin/go-nfsv4",
            backendKind: NTFSBackendKind.none,
            helperServiceStatus: .notRegistered,
            isDeveloperIDSigned: true,
            osSupportsFSKit: false,
            localBridgeReady: false
        )
        let readyDevIDEnv = OnboardingEnvironmentSnapshot(
            fskitEmbedded: true,
            fuseTPath: nil,
            backendKind: NTFSBackendKind.fskit,
            helperServiceStatus: .notRegistered,
            isDeveloperIDSigned: true,
            osSupportsFSKit: true,
            localBridgeReady: false,
            fskitEnabled: false
        )
        let enabledDevIDEnv = OnboardingEnvironmentSnapshot(
            fskitEmbedded: true,
            fuseTPath: nil,
            backendKind: NTFSBackendKind.fskit,
            helperServiceStatus: .enabled,
            isDeveloperIDSigned: true,
            osSupportsFSKit: true,
            localBridgeReady: false,
            fskitEnabled: true
        )
        let macOS14AdHocOutsideAppsEnv = OnboardingEnvironmentSnapshot(
            fskitEmbedded: true,
            fuseTPath: nil,
            backendKind: NTFSBackendKind.none,
            helperServiceStatus: .notRegistered,
            isDeveloperIDSigned: false,
            osSupportsFSKit: false,
            localBridgeReady: false,
            hasLocalDriverBinary: true,
            runningFromApplications: false
        )
        precondition(!adHocFSKitEnv.fskitImmediatelyReady, "ad-hoc build must not mark FSKit immediately ready")
        precondition(!adHocFSKitEnv.usesSMAppServiceRegistration, "ad-hoc build must use legacy Install NTFS Service button, not SMAppService")
        precondition(!macOS14DevIDEnv.fskitImmediatelyReady, "macOS 14 must not mark FSKit immediately ready")
        precondition(readyDevIDEnv.fskitImmediatelyReady, "Developer ID build on macOS 15.4+ with embedded FSKit marks FSKit capable")
        precondition(!readyDevIDEnv.isFSKitActive, "embedded FSKit not yet enabled in System Settings must NOT claim active ready")
        precondition(enabledDevIDEnv.isFSKitActive, "embedded FSKit enabled in System Settings must report active ready")
        precondition(readyDevIDEnv.usesSMAppServiceRegistration, "Developer ID build uses canonical SMAppService Register Background Service button")
        precondition(AppBrandIconView.resolveBundledIcon() == nil, "bare CLI test binary uses pure SwiftUI geometric fallback icon")
        precondition(resolvedServiceAppURL(installedPath: "/tmp/svc.app", fileExists: { $0 == "/tmp/svc.app" }).path == "/tmp/svc.app")

        for (tag, envSnap) in [
            ("none", previewEnv),
            ("adhoc-fskit", adHocFSKitEnv),
            ("devid-fskit-pending", readyDevIDEnv),
            ("devid-fskit-enabled", enabledDevIDEnv),
            ("macos14-devid", macOS14DevIDEnv),
            ("macos14-outside-apps", macOS14AdHocOutsideAppsEnv),
        ] {
            for step in 0...2 {
                let stepPath = tempDir.appendingPathComponent("mountbridge-uitest-onboarding-\(tag)-\(step).png").path
                renderRetinaPNG(
                    OnboardingView(model: model, initialStep: step, previewSnapshot: envSnap),
                    size: NSSize(width: 600, height: 560),
                    appearance: NSAppearance(named: .aqua)!,
                    scale: 1,
                    to: stepPath
                )
                _ = try? FileManager.default.removeItem(atPath: stepPath)
            }
        }

        for tab in SettingsTab.allCases {
            let tabPath = tempDir.appendingPathComponent("mountbridge-uitest-settings-\(tab.rawValue).png").path
            renderRetinaPNG(
                SettingsView(model: model, initialTab: tab),
                size: NSSize(width: 600, height: 560),
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 1,
                to: tabPath
            )
            _ = try? FileManager.default.removeItem(atPath: tabPath)
        }

        for tab in HelpTab.allCases {
            let helpPath = tempDir.appendingPathComponent("mountbridge-uitest-help-\(tab.rawValue).png").path
            renderRetinaPNG(
                HelpView(model: model, initialTab: tab),
                size: NSSize(width: 640, height: 580),
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 1,
                to: helpPath
            )
            _ = try? FileManager.default.removeItem(atPath: helpPath)
        }
        let aboutPath = tempDir.appendingPathComponent("mountbridge-uitest-about.png").path
        renderRetinaPNG(
            AboutView(model: model),
            size: NSSize(width: 460, height: 420),
            appearance: NSAppearance(named: .darkAqua)!,
            scale: 1,
            to: aboutPath
        )
        _ = try? FileManager.default.removeItem(atPath: aboutPath)

        // 7b. 50-language support, system locale resolution & RTL rendering checks
        precondition(AppLanguage.supportedLanguageCodes.count == 50, "expected exactly 50 supported languages")
        precondition(Set(AppLanguage.supportedLanguageCodes).count == 50, "all 50 language codes must be unique")
        for lang in AppLanguage.allCases {
            precondition(!lang.displayName.isEmpty, "displayName must be non-empty for \(lang.rawValue)")
        }
        precondition(AppLanguage.ar.isRTL && AppLanguage.fa.isRTL && AppLanguage.ur.isRTL && AppLanguage.he.isRTL, "RTL languages must report isRTL")
        precondition(!AppLanguage.en.isRTL && !AppLanguage.ru.isRTL && !AppLanguage.ja.isRTL && !AppLanguage.zhHans.isRTL, "LTR languages must not report isRTL")
        precondition(L10n.resolveSystemLanguageCode(preferredLanguages: ["zh-Hans-CN"]) == "zh-Hans")
        precondition(L10n.resolveSystemLanguageCode(preferredLanguages: ["zh-HK"]) == "zh-Hant")
        precondition(L10n.resolveSystemLanguageCode(preferredLanguages: ["pt-PT"]) == "pt-PT")
        precondition(L10n.resolveSystemLanguageCode(preferredLanguages: ["pt-BR"]) == "pt-BR")
        precondition(L10n.resolveSystemLanguageCode(preferredLanguages: ["sr-Latn-RS"]) == "sr")
        precondition(L10n.resolveSystemLanguageCode(preferredLanguages: ["ar-SA"]) == "ar")
        precondition(L10n.resolveSystemLanguageCode(preferredLanguages: ["ja-JP"]) == "ja")

        for lang in [AppLanguage.ar, .zhHans, .ja, .de, .ru, .hi, .ta] {
            L10n.withLanguage(lang) {
                precondition(L10n.isRTL == lang.isRTL, "L10n.isRTL mismatch for \(lang.rawValue)")
                let locPath = tempDir.appendingPathComponent("mountbridge-uitest-lang-\(lang.rawValue).png").path
                renderRetinaPNG(
                    MainView(model: model),
                    size: NSSize(width: 660, height: 600),
                    appearance: NSAppearance(named: .darkAqua)!,
                    scale: 1,
                    to: locPath
                )
                _ = try? FileManager.default.removeItem(atPath: locPath)
            }
        }

        // 7c. Narrow-width & RTL rendering checks across Onboarding, Settings, Help, and About
        for lang in [AppLanguage.ar, .de, .ru, .ta] {
            L10n.withLanguage(lang) {
                let onbPath = tempDir.appendingPathComponent("mountbridge-uitest-narrow-onb-\(lang.rawValue).png").path
                renderRetinaPNG(
                    OnboardingView(model: model, initialStep: 0, previewSnapshot: macOS14AdHocOutsideAppsEnv),
                    size: NSSize(width: 540, height: 460),
                    appearance: NSAppearance(named: .darkAqua)!,
                    scale: 1,
                    to: onbPath
                )
                _ = try? FileManager.default.removeItem(atPath: onbPath)

                let setPath = tempDir.appendingPathComponent("mountbridge-uitest-narrow-set-\(lang.rawValue).png").path
                renderRetinaPNG(
                    SettingsView(model: model, initialTab: .ejection),
                    size: NSSize(width: 540, height: 460),
                    appearance: NSAppearance(named: .darkAqua)!,
                    scale: 1,
                    to: setPath
                )
                _ = try? FileManager.default.removeItem(atPath: setPath)

                for helpTab in [HelpTab.shortcuts, .support] {
                    let hlpPath = tempDir.appendingPathComponent("mountbridge-uitest-narrow-help-\(lang.rawValue)-\(helpTab.rawValue).png").path
                    renderRetinaPNG(
                        HelpView(model: model, initialTab: helpTab),
                        size: NSSize(width: 560, height: 460),
                        appearance: NSAppearance(named: .darkAqua)!,
                        scale: 1,
                        to: hlpPath
                    )
                    _ = try? FileManager.default.removeItem(atPath: hlpPath)
                }

                let abtPath = tempDir.appendingPathComponent("mountbridge-uitest-narrow-about-\(lang.rawValue).png").path
                renderRetinaPNG(
                    AboutView(model: model),
                    size: NSSize(width: 440, height: 400),
                    appearance: NSAppearance(named: .darkAqua)!,
                    scale: 1,
                    to: abtPath
                )
                _ = try? FileManager.default.removeItem(atPath: abtPath)
            }
        }

        // 8. Lifecycle, Status Bar, Bundle ID Validation, Guard Log Tail & Menu Bar Disambiguation checks
        // 8a. Thread-safe Model.quitting & pausedForSleep
        let concurrencyGroup = DispatchGroup()
        for idx in 0..<24 {
            concurrencyGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                model.pausedForSleep = (idx % 2 == 0)
                _ = model.pausedForSleep
                model.quitting = false
                _ = model.quitting
                concurrencyGroup.leave()
            }
        }
        concurrencyGroup.wait()
        model.pausedForSleep = false
        model.quitting = false

        // 8b. Status bar adaptive icons & warning priority over safe checkmark (partial Eject All failure)
        let safeCard = EjectCard(whole: "disk4", name: "Drive A", message: "Safe", running: false, warning: false)
        let failedCard = EjectCard(whole: "disk5", name: "Drive B", message: "Busy", running: false, warning: true)
        let runningCard = EjectCard(whole: "disk6", name: "Drive C", message: "Ejecting…", running: true, warning: false)
        precondition(
            AppDelegate.statusBarSymbol(cards: ["disk4": safeCard, "disk5": failedCard], warning: false, ntfsPermissionRequired: false).symbolName == "externaldrive.badge.exclamationmark",
            "partial Eject All failure must show warning icon, not safe checkmark"
        )
        precondition(
            AppDelegate.statusBarSymbol(cards: ["disk4": safeCard], warning: false, ntfsPermissionRequired: true).symbolName == "externaldrive.badge.exclamationmark",
            "ntfsPermissionRequired must show warning icon even if a drive was ejected safely"
        )
        precondition(
            AppDelegate.statusBarSymbol(cards: ["disk4": safeCard, "disk6": runningCard], warning: true, ntfsPermissionRequired: true).symbolName == "eject.circle.fill",
            "active ejection must show ejecting icon"
        )
        precondition(
            AppDelegate.statusBarSymbol(cards: ["disk4": safeCard], warning: false, ntfsPermissionRequired: false).symbolName == "externaldrive.badge.checkmark",
            "all-safe ejection with no warnings must show safe drive checkmark"
        )
        precondition(
            AppDelegate.statusBarSymbol(cards: [:], warning: false, ntfsPermissionRequired: false).symbolName == "externaldrive.fill",
            "idle healthy state with connected drives must show filled externaldrive icon"
        )
        precondition(
            AppDelegate.statusBarSymbol(cards: [:], warning: false, ntfsPermissionRequired: false, hasConnectedDrives: false).symbolName == "externaldrive",
            "idle state with 0 connected drives must show subtle outline externaldrive icon"
        )

        // 8b2. exFAT display formatting, differentiated hardware drive symbols & smart status banner visibility
        let exfatVol = Volume([
            "DeviceIdentifier": "disk15s1",
            "VolumeName": "Camera Card",
            "WholeMediaName": "Apple SDXC Reader",
            "FilesystemType": "exfat",
            "Internal": false,
            "MountPoint": "/Volumes/Camera Card",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "EXFAT-1",
        ], whole: "disk15")
        let nvmeVol = Volume([
            "DeviceIdentifier": "disk16s1",
            "VolumeName": "Studio Scratch",
            "WholeMediaName": "External NVMe SSD",
            "FilesystemType": "apfs",
            "Internal": false,
            "MountPoint": "/Volumes/Studio Scratch",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "NVME-1",
        ], whole: "disk16")
        let hddVol = Volume([
            "DeviceIdentifier": "disk17s1",
            "VolumeName": "Backup Drive",
            "WholeMediaName": "External Desktop HDD",
            "FilesystemType": "ntfs",
            "Internal": false,
            "MountPoint": "/Volumes/Backup Drive",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "HDD-1",
        ], whole: "disk17")
        precondition(exfatVol.label == "exFAT", "Volume.label must return canonical exFAT casing")
        precondition(displayFilesystemLabel(exfatVol) == "exFAT", "exFAT must be formatted with proper casing")
        precondition(driveHardwareSymbol(for: exfatVol) == "sdcard.fill", "SD/Card Reader uses sdcard.fill")
        precondition(driveHardwareSymbol(for: nvmeVol) == "internaldrive.fill", "NVMe/SSD uses internaldrive.fill")
        precondition(driveHardwareSymbol(for: hddVol) == "externaldrive.fill", "External HDD/USB uses externaldrive.fill")
        precondition(volumeCardIconStyle(hddVol, healthKind: nil).symbol == "externaldrive.fill", "mounted RW HDD uses filled externaldrive symbol")
        precondition(volumeCardIconStyle(exfatVol, healthKind: nil).symbol == "sdcard.fill", "mounted RW SD card uses sdcard.fill")
        precondition(volumeCardIconStyle(nvmeVol, healthKind: nil).symbol == "internaldrive.fill", "mounted RW NVMe uses internaldrive.fill")
        precondition(volumeCardIconStyle(exfatVol, healthKind: .needsRepair).symbol == "externaldrive.badge.exclamationmark", "needsRepair drive uses warning symbol")
        var roVol = hddVol
        roVol.readOnly = true
        precondition(driveHardwareSymbol(for: roVol) == "externaldrive.badge.exclamationmark", "mounted read-only drive uses attention symbol")
        precondition(volumeCardIconStyle(roVol, healthKind: nil).symbol == "externaldrive.badge.exclamationmark", "read-only drive uses attention symbol")
        var unmountedVol = hddVol
        unmountedVol.mount = ""
        precondition(volumeCardIconStyle(unmountedVol, healthKind: nil).symbol == "externaldrive", "unmounted drive uses outline symbol")
        var lockedVol = hddVol
        lockedVol.locked = true
        precondition(driveHardwareSymbol(for: lockedVol) == "lock.fill", "locked drive uses lock.fill")
        precondition(volumeCardIconStyle(lockedVol, healthKind: nil).symbol == "lock.fill", "locked drive uses lock.fill symbol")
        var rawVol = hddVol
        rawVol.unpartitionedPlaceholder = true
        precondition(driveHardwareSymbol(for: rawVol) == "externaldrive.badge.exclamationmark", "unpartitioned drive uses attention symbol")
        precondition(
            AppDelegate.statusBarTooltip(mountedCount: 2).contains("2"),
            "status bar tooltip includes mounted drive count when > 0"
        )
        precondition(
            AppDelegate.statusBarTooltip(mountedCount: 0) == "MountBridge",
            "status bar tooltip falls back to MountBridge when 0 mounted"
        )
        precondition(
            !MainView.shouldShowStatusBanner(
                message: L("ui.status.drives_ready", "External drives ready."),
                warning: false,
                initialized: true,
                busy: false,
                refreshing: false
            ),
            "static idle ready message must not waste space on top status banner"
        )
        precondition(
            !MainView.shouldShowStatusBanner(
                message: L("ui.status.drives_ready", "External drives ready."),
                warning: false,
                initialized: true,
                busy: false,
                refreshing: true
            ),
            "periodic or manual refresh must not flash status banner and cause layout jitter"
        )
        precondition(
            MainView.shouldShowStatusBanner(
                message: L("ui.status.drives_ready", "External drives ready."),
                warning: true,
                initialized: true,
                busy: false,
                refreshing: false
            ),
            "warning must always show top status banner"
        )
        precondition(
            MainView.shouldShowStatusBanner(
                message: "Mount path copied: /Volumes/Archive",
                warning: false,
                initialized: true,
                busy: false,
                refreshing: false
            ),
            "active feedback message must show top status banner"
        )

        // 8c. diskDisappeared prunes resolvedVolumeFS
        let disappearedIdentity = model.volumes[0].identity
        model.resolvedVolumeFS[disappearedIdentity] = "ntfs"
        model.diskDisappeared(model.volumes[0].whole)
        precondition(model.resolvedVolumeFS[disappearedIdentity] == nil, "diskDisappeared must prune resolvedVolumeFS")

        // 8d. SettingsView live bundle ID validation
        precondition(SettingsView.isValidBundleID("com.company.App"))
        precondition(SettingsView.isValidBundleID("org.mozilla.firefox-nightly"))
        precondition(!SettingsView.isValidBundleID(""))
        precondition(!SettingsView.isValidBundleID("Safari"))
        precondition(!SettingsView.isValidBundleID(".com.app"))
        precondition(!SettingsView.isValidBundleID("com.app."))
        precondition(!SettingsView.isValidBundleID("com..app"))
        precondition(!SettingsView.isValidBundleID("com.bad space"))

        // 8e. Tail-only guard.log reader handles files larger than maxBytes cleanly
        let tailLogURL = tempDir.appendingPathComponent("mountbridge-uitest-guard-\(UUID().uuidString).log")
        let bigPrefix = String(repeating: "A", count: 12000)
        let tailMarker = "END_GUARD_LOG_MARKER\n"
        try! (bigPrefix + tailMarker).write(to: tailLogURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tailLogURL) }
        let readTail = Model.readGuardLogTail(path: tailLogURL.path, maxBytes: 8192)
        precondition(readTail != nil && readTail!.utf8.count <= 8192, "readGuardLogTail must cap bytes to maxBytes")
        precondition(readTail!.hasSuffix(tailMarker), "readGuardLogTail must preserve exact file tail")

        // 8f. Rich Menu Bar dropdown (disambiguation, per-drive submenus, quick toggles) & AppKit Main Menu
        let menuDelegate = AppDelegate()
        menuDelegate.model.setLanguage(.en)
        menuDelegate.model.initialized = true
        menuDelegate.model.message = L("ui.status.drives_ready", "External drives ready.")
        menuDelegate.model.volumes = [
            Volume([
                "DeviceIdentifier": "disk10s1",
                "VolumeName": "NO NAME",
                "FilesystemType": "exfat",
                "Internal": false,
                "MountPoint": "/Volumes/NO NAME",
                "MountAccessKnown": true,
                "WritableVolume": true,
                "TotalSize": NSNumber(value: Int64(128_000_000_000)),
                "TotalCapacity": NSNumber(value: Int64(128_000_000_000)),
                "AvailableSpace": NSNumber(value: Int64(64_000_000_000)),
                "VolumeUUID": "DUP-1",
            ], whole: "disk10"),
            Volume([
                "DeviceIdentifier": "disk11s1",
                "VolumeName": "NO NAME",
                "FilesystemType": "exfat",
                "Internal": false,
                "MountPoint": "/Volumes/NO NAME 1",
                "MountAccessKnown": true,
                "WritableVolume": true,
                "TotalSize": NSNumber(value: Int64(256_000_000_000)),
                "TotalCapacity": NSNumber(value: Int64(256_000_000_000)),
                "AvailableSpace": NSNumber(value: Int64(100_000_000_000)),
                "VolumeUUID": "DUP-2",
            ], whole: "disk11"),
        ]
        let testMenu = NSMenu()
        menuDelegate.menuWillOpen(testMenu)
        let drive10Item = testMenu.items.first { $0.title.contains("NO NAME (disk10)") }
        let drive11Item = testMenu.items.first { $0.title.contains("NO NAME (disk11)") }
        precondition(drive10Item != nil, "menu bar must disambiguate duplicate drive disk10")
        precondition(drive11Item != nil, "menu bar must disambiguate duplicate drive disk11")
        precondition(drive10Item?.image != nil, "drive menu item must have SF Symbol icon")
        precondition(AppDelegate.menuDriveSubtitle(menuDelegate.model.volumes[0]).contains("exFAT"), "drive subtitle formats exFAT nicely")
        let subTitles10 = drive10Item?.submenu?.items.map(\.title) ?? []
        precondition(subTitles10.contains("Open"), "per-drive submenu must include Open")
        precondition(subTitles10.contains("Open in Terminal"), "per-drive submenu must include Open in Terminal")
        precondition(subTitles10.contains("Copy Mount Path"), "per-drive submenu must include Copy Mount Path")
        precondition(subTitles10.contains("Check & Repair…"), "per-drive submenu must include Check & Repair…")
        precondition(subTitles10.contains("Exclude from Eject All"), "per-drive submenu must include Exclude from Eject All")
        precondition(subTitles10.contains(where: { $0.contains("Format Disk disk10") }), "per-drive submenu must include Format Disk")
        precondition(subTitles10.contains("Eject Drive"), "per-drive submenu must include Eject Drive")
        let topTitles = testMenu.items.map(\.title)
        precondition(topTitles.contains("Refresh Drives"), "menu bar dropdown must include Refresh Drives")
        precondition(topTitles.contains("Open Disk Utility"), "menu bar dropdown must include Open Disk Utility")
        let sleepItem = testMenu.items.first { $0.action == #selector(AppDelegate.toggleEjectOnSleepMenu) }
        let junkItem = testMenu.items.first { $0.action == #selector(AppDelegate.toggleCleanJunkMenu) }
        precondition(sleepItem != nil && junkItem != nil, "menu bar dropdown must include sleep & junk cleanup quick toggles")
        precondition(sleepItem?.title == "Auto-Eject on Sleep", "classic status menu sleep toggle must use concise Title Case, got: \(sleepItem?.title ?? "")")
        precondition(junkItem?.title == "Clean .DS_Store Before Ejecting", "classic status menu metadata toggle must use concise Title Case, got: \(junkItem?.title ?? "")")

        // 8g. AppKit 7-menu Main Menu structure (MountBridge | File | Drives | Edit | View | Window | Help)
        menuDelegate.model.selectedWhole = "disk10"
        menuDelegate.setupMainMenu()
        let mainMenuTitles = NSApp.mainMenu?.items.compactMap { $0.submenu?.title } ?? []
        precondition(NSApp.mainMenu?.items.count == 7, "Main Menu must contain exactly 7 top-level menus")
        precondition(mainMenuTitles.contains("File"), "Main Menu must contain standard File top-level menu")
        precondition(mainMenuTitles.contains("Drives"), "Main Menu must contain dedicated Drives top-level menu")
        precondition(mainMenuTitles.contains("Edit"), "Main Menu must contain Edit menu")
        precondition(mainMenuTitles.contains("View"), "Main Menu must contain View menu")
        precondition(mainMenuTitles.contains("Window"), "Main Menu must contain Window menu")
        precondition(mainMenuTitles.contains("Help"), "Main Menu must contain Help menu")
        precondition(NSApp.servicesMenu != nil, "NSApp.servicesMenu must be wired in App menu")

        let fileSubmenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "File" }?.submenu
        let fileActions = fileSubmenu?.items.compactMap(\.action) ?? []
        precondition(fileActions.contains(#selector(AppDelegate.show)), "File menu must contain Open MountBridge (⌘0)")
        precondition(fileActions.contains(#selector(NSWindow.performClose(_:))), "File menu must contain Close Window (⌘W)")
        precondition(fileActions.contains(#selector(AppDelegate.exportDiagnosticsMenu)), "File menu must contain Export Diagnostics Report… (⇧⌘S)")
        precondition(fileActions.contains(#selector(AppDelegate.openDiskUtilityMenu)), "File menu must contain Open Disk Utility")
        precondition(!fileActions.contains(#selector(AppDelegate.openLogMenu)), "File menu must not duplicate Logs & Diagnostics from View")
        let exportDiagItem = fileSubmenu?.items.first { $0.action == #selector(AppDelegate.exportDiagnosticsMenu) }
        precondition(exportDiagItem?.title == "Export Diagnostics Report…", "Export Diagnostics item title mismatch")
        precondition(exportDiagItem?.keyEquivalent == "s" && exportDiagItem?.keyEquivalentModifierMask == [.command, .shift], "Export Diagnostics shortcut must be ⇧⌘S")

        let drivesSubmenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "Drives" }?.submenu
        let drivesActions = drivesSubmenu?.items.compactMap(\.action) ?? []
        precondition(drivesActions.contains(#selector(AppDelegate.openSelectedDriveMenu)), "Drives menu must contain Open Selected Drive")
        precondition(drivesActions.contains(#selector(AppDelegate.openSelectedTerminalMenu)), "Drives menu must contain Open in Terminal")
        precondition(drivesActions.contains(#selector(AppDelegate.copySelectedPathMenu)), "Drives menu must contain Copy Mount Path")
        precondition(drivesActions.contains(#selector(AppDelegate.mountOrEnableWriteSelectedMenu)), "Drives menu must contain contextual Mount / Enable Write")
        precondition(drivesActions.contains(#selector(AppDelegate.inspectSelectedDriveMenu)), "Drives menu must contain Check & Repair…")
        precondition(drivesActions.contains(#selector(AppDelegate.formatSelectedMenu)), "Drives menu must contain Format Disk…")
        precondition(drivesActions.contains(#selector(AppDelegate.toggleSelectedExcludeMenu)), "Drives menu must contain Exclude from Eject All")
        precondition(drivesActions.contains(#selector(AppDelegate.ejectSelectedDriveMenu)), "Drives menu must contain Eject Selected Drive")
        precondition(drivesActions.contains(#selector(AppDelegate.ejectAllMenu)), "Drives menu must contain Eject All Drives")
        precondition(drivesActions.contains(#selector(AppDelegate.refreshMenu)), "Drives menu must contain Refresh Drives")

        let openSelProbe = drivesSubmenu!.items.first { $0.action == #selector(AppDelegate.openSelectedDriveMenu) }!
        let mountWriteProbe = drivesSubmenu!.items.first { $0.action == #selector(AppDelegate.mountOrEnableWriteSelectedMenu) }!
        let formatSelProbe = drivesSubmenu!.items.first { $0.action == #selector(AppDelegate.formatSelectedMenu) }!
        let ejectSelProbe = drivesSubmenu!.items.first { $0.action == #selector(AppDelegate.ejectSelectedDriveMenu) }!
        precondition(menuDelegate.validateMenuItem(openSelProbe), "Open Selected Drive enabled when mounted drive is selected")
        precondition(openSelProbe.title == "Open “NO NAME”", "dynamic open title reflects selected drive, got: \(openSelProbe.title)")
        precondition(!menuDelegate.validateMenuItem(mountWriteProbe) && mountWriteProbe.isHidden, "Mount / Enable Write hidden when mounted R/W drive is selected")
        precondition(menuDelegate.validateMenuItem(formatSelProbe) && formatSelProbe.title.contains("disk10"), "Format Disk enabled when idle drive is selected")
        precondition(menuDelegate.validateMenuItem(ejectSelProbe), "Eject Selected Drive enabled when idle drive is selected")
        precondition(ejectSelProbe.title == "Eject “NO NAME”", "dynamic eject title reflects selected drive, got: \(ejectSelProbe.title)")

        // Contextual Mount / Enable Write menu item states (unmounted & read-only NTFS)
        let unmountedDrive = Volume([
            "DeviceIdentifier": "disk12s1",
            "VolumeName": "ColdDisk",
            "FilesystemType": "exfat",
            "Internal": false,
            "MountPoint": "",
            "MountAccessKnown": false,
            "WritableVolume": false,
            "VolumeUUID": "UNM-1",
        ], whole: "disk12")
        let roNTFSDrive = Volume([
            "DeviceIdentifier": "disk13s1",
            "VolumeName": "WinNTFS",
            "FilesystemType": "ntfs",
            "Internal": false,
            "MountPoint": "/Volumes/WinNTFS",
            "MountAccessKnown": true,
            "WritableVolume": false,
            "VolumeUUID": "RONTFS-1",
        ], whole: "disk13")
        menuDelegate.model.ntfsReady = true
        menuDelegate.model.volumes.append(contentsOf: [unmountedDrive, roNTFSDrive])
        menuDelegate.model.selectedWhole = "disk12"
        precondition(menuDelegate.validateMenuItem(mountWriteProbe) && !mountWriteProbe.isHidden && mountWriteProbe.title == "Mount", "Mount visible & enabled for unmounted drive")
        menuDelegate.model.selectedWhole = "disk13"
        precondition(menuDelegate.validateMenuItem(mountWriteProbe) && !mountWriteProbe.isHidden && mountWriteProbe.title == "Enable Write", "Enable Write visible & enabled for read-only NTFS drive when ntfsReady")

        menuDelegate.model.selectedWhole = nil
        precondition(!menuDelegate.validateMenuItem(openSelProbe), "Open Selected Drive disabled when no drive selected")
        precondition(openSelProbe.title == "Open Selected Drive", "fallback open title when no drive selected")
        precondition(!menuDelegate.validateMenuItem(formatSelProbe), "Format Disk disabled when no drive selected")
        precondition(!menuDelegate.validateMenuItem(ejectSelProbe), "Eject Selected Drive disabled when no drive selected")
        precondition(ejectSelProbe.title == "Eject Selected Drive", "fallback eject title when no drive selected")

        let viewSubmenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "View" }?.submenu
        let viewActions = viewSubmenu?.items.compactMap(\.action) ?? []
        precondition(viewActions.contains(#selector(AppDelegate.toggleMenuBarCountMenu)), "View menu must contain Show Drive Count in Menu Bar")
        precondition(viewActions.contains(#selector(AppDelegate.openLogMenu)), "View menu must contain Logs & Diagnostics (⌘L)")
        precondition(!viewActions.contains(#selector(AppDelegate.openDiskUtilityMenu)), "View menu must omit Disk Utility (lives in File)")
        precondition(!viewActions.contains(#selector(AppDelegate.ejectAllMenu)), "Eject All must be moved out of View menu")
        let countMenuProbe = viewSubmenu?.items.first { $0.action == #selector(AppDelegate.toggleMenuBarCountMenu) }
        precondition(countMenuProbe?.title == "Show Drive Count in Menu Bar", "View drive count toggle must use Title Case key")

        let helpSubmenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "Help" }?.submenu
        let helpActions = helpSubmenu?.items.compactMap(\.action) ?? []
        precondition(helpActions.contains(#selector(AppDelegate.openHelpWindow)), "Help menu must contain MountBridge Help (⌘?)")
        precondition(helpActions.contains(#selector(AppDelegate.openOnboardingMenu)), "Help menu must contain NTFS Setup Wizard…")
        precondition(helpActions.contains(#selector(AppDelegate.copyDiagnosticsMenu)), "Help menu must contain Copy Diagnostics")
        precondition(helpActions.contains(#selector(AppDelegate.openLicensesFolderMenu)), "Help menu must contain Open Licenses Folder")
        precondition(!helpActions.contains(#selector(AppDelegate.openLogMenu)), "Help menu must omit duplicate Logs & Diagnostics")
        precondition(!helpActions.contains(#selector(AppDelegate.openAboutWindow)), "Help menu must omit duplicate About MountBridge")

        let winSubmenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "Window" }?.submenu
        precondition(!(winSubmenu?.items.compactMap(\.action).contains(#selector(NSWindow.performClose(_:))) ?? false), "Close must be moved out of Window menu")
        let refreshProbe = NSMenuItem(title: "Refresh", action: #selector(AppDelegate.refreshMenu), keyEquivalent: "r")
        menuDelegate.model.globalBusy = false
        menuDelegate.model.refreshing = false
        precondition(menuDelegate.validateMenuItem(refreshProbe), "refreshMenu enabled when idle")
        menuDelegate.model.refreshing = true
        precondition(!menuDelegate.validateMenuItem(refreshProbe), "refreshMenu disabled while refreshing")
        menuDelegate.model.refreshing = false

        // 8h. Drag & drop volume matching, Exclude from Eject All, Global Hotkey descriptors, keyboard selection & MenuBarPopoverView layout
        let nestedOuter = Volume([
            "DeviceIdentifier": "disk20s1",
            "VolumeName": "Archive",
            "FilesystemType": "apfs",
            "Internal": false,
            "MountPoint": "/Volumes/Archive",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "OUTER-1",
        ], whole: "disk20")
        let nestedInner = Volume([
            "DeviceIdentifier": "disk21s1",
            "VolumeName": "SubArchive",
            "FilesystemType": "apfs",
            "Internal": false,
            "MountPoint": "/Volumes/Archive/Sub",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "INNER-1",
        ], whole: "disk21")
        let internalFake = Volume([
            "DeviceIdentifier": "disk1s1",
            "VolumeName": "Macintosh HD",
            "FilesystemType": "apfs",
            "Internal": true,
            "MountPoint": "/Volumes/InternalData",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "INT-1",
        ], whole: "disk1")
        let dropPool = model.volumes + [nestedOuter, nestedInner, internalFake]

        precondition(
            Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/Studio NVMe"), volumes: dropPool)?.whole == "disk4",
            "exact external mount path matches drive"
        )
        precondition(
            Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/Studio NVMe/Projects/Edit.mov"), volumes: dropPool)?.whole == "disk4",
            "subfolder inside external mount path matches drive"
        )
        precondition(
            Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/Studio NVMe 2/file.txt"), volumes: dropPool) == nil,
            "prefix collision without path separator must not match"
        )
        precondition(
            Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/Archive/Sub/clip.mp4"), volumes: dropPool)?.whole == "disk21",
            "longest mountPath prefix wins for nested mount points"
        )
        precondition(
            Model.volumeForDroppedURL(URL(fileURLWithPath: "/"), volumes: dropPool) == nil,
            "root path / must be rejected"
        )
        precondition(
            Model.volumeForDroppedURL(URL(fileURLWithPath: "/System/Library"), volumes: dropPool) == nil,
            "system path must be rejected"
        )
        precondition(
            Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/InternalData/doc.txt"), volumes: dropPool) == nil,
            "internal disk mount must be rejected"
        )
        precondition(
            Model.volumeForDroppedURL(URL(string: "https://example.com/file")!, volumes: dropPool) == nil,
            "non-file URL must be rejected"
        )
        // Symlink resolution test using a real temporary mount path
        let fakeMountDir = tempDir.appendingPathComponent("mountbridge-drop-vol-\(UUID().uuidString)", isDirectory: true)
        let fakeLinkURL = tempDir.appendingPathComponent("mountbridge-drop-link-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: fakeMountDir, withIntermediateDirectories: true)
        try! FileManager.default.createSymbolicLink(at: fakeLinkURL, withDestinationURL: fakeMountDir)
        defer {
            try? FileManager.default.removeItem(at: fakeLinkURL)
            try? FileManager.default.removeItem(at: fakeMountDir)
        }
        let symlinkVol = Volume([
            "DeviceIdentifier": "disk22s1",
            "VolumeName": "SymlinkDrive",
            "FilesystemType": "exfat",
            "Internal": false,
            "MountPoint": fakeMountDir.path,
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "SYM-1",
        ], whole: "disk22")
        precondition(
            Model.volumeForDroppedURL(fakeLinkURL.appendingPathComponent("note.txt"), volumes: [symlinkVol])?.whole == "disk22",
            "symlink path resolves cleanly to target external volume"
        )

        // Exclude from Eject All persistence, fallback key, and all-excluded calm message
        let noUUIDVol = Volume([
            "DeviceIdentifier": "disk25s1",
            "VolumeName": "ThumbUSB",
            "FilesystemType": "msdos",
            "Internal": false,
            "MountPoint": "/Volumes/ThumbUSB",
            "MountAccessKnown": true,
            "WritableVolume": true,
        ], whole: "disk25")
        precondition(Model.ejectAllExclusionKey(for: model.volumes[0]) == "SHOWCASE-disk4s1", "UUID used when present")
        precondition(Model.ejectAllExclusionKey(for: noUUIDVol) == "whole:disk25:ThumbUSB", "whole+name fallback when UUID is empty")
        let pinModel = makeShowcaseModel()
        pinModel.excludedFromEjectAllIDs = []
        for vol in pinModel.volumes {
            precondition(!pinModel.isExcludedFromEjectAll(vol))
            pinModel.toggleExcludeFromEjectAll(vol)
            precondition(pinModel.isExcludedFromEjectAll(vol))
        }
        precondition(
            Set(UserDefaults.standard.stringArray(forKey: "excludedFromEjectAllIDs") ?? []) == pinModel.excludedFromEjectAllIDs,
            "excludedFromEjectAllIDs persists to UserDefaults"
        )
        pinModel.ejectAll()
        precondition(!pinModel.warning, "all-excluded message must be calm (non-warning)")
        precondition(
            pinModel.message == L("ui.msg.all_excluded", "All connected drives are excluded from Eject All. Eject individual drives if needed."),
            "all-excluded ejectAll must report ui.msg.all_excluded, got: \(pinModel.message)"
        )
        pinModel.toggleExcludeFromEjectAll(pinModel.volumes[0])
        precondition(!pinModel.isExcludedFromEjectAll(pinModel.volumes[0]), "toggling pinned volume removes exclusion")
        pinModel.excludedFromEjectAllIDs = []

        // Multi-partition whole-disk Pinned (Exclude from Eject All) consistency
        let multiPart1 = Volume([
            "DeviceIdentifier": "disk30s1",
            "VolumeName": "WorkData",
            "FilesystemType": "ntfs",
            "Internal": false,
            "MountPoint": "/Volumes/WorkData",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "MULTI-P1",
        ], whole: "disk30")
        let multiPart2 = Volume([
            "DeviceIdentifier": "disk30s2",
            "VolumeName": "ScratchAPFS",
            "FilesystemType": "apfs",
            "Internal": false,
            "MountPoint": "/Volumes/ScratchAPFS",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "VolumeUUID": "MULTI-P2",
        ], whole: "disk30")
        let multiModel = makeShowcaseModel()
        multiModel.excludedFromEjectAllIDs = []
        multiModel.volumes = [multiPart1, multiPart2]
        precondition(!multiModel.isWholeExcludedFromEjectAll("disk30"), "multi-partition whole disk starts unpinned")
        multiModel.toggleExcludeWholeFromEjectAll("disk30")
        precondition(multiModel.isWholeExcludedFromEjectAll("disk30"), "toggling whole disk pins the physical disk")
        precondition(multiModel.isExcludedFromEjectAll(multiPart1) && multiModel.isExcludedFromEjectAll(multiPart2), "toggling whole disk pins ALL partitions together")
        // Simulate partial legacy state (only 1 partition excluded) -> whole disk still reports pinned and toggling clears all partitions
        multiModel.excludedFromEjectAllIDs.remove(Model.ejectAllExclusionKey(for: multiPart2))
        precondition(multiModel.isWholeExcludedFromEjectAll("disk30"), "any excluded partition marks whole physical disk as pinned")
        multiModel.toggleExcludeWholeFromEjectAll("disk30")
        precondition(!multiModel.isWholeExcludedFromEjectAll("disk30") && !multiModel.isExcludedFromEjectAll(multiPart1) && !multiModel.isExcludedFromEjectAll(multiPart2), "unpinning whole disk clears ALL partitions together")
        multiModel.excludedFromEjectAllIDs = []

        // Global Hotkey Carbon descriptors, presets, Bool registration result & conflict property
        precondition(GlobalHotKeyManager.carbonDescriptor(for: .off) == nil, ".off has nil Carbon descriptor")
        let desc1 = GlobalHotKeyManager.carbonDescriptor(for: .ctrlOptCmdE)
        precondition(desc1?.keyCode == UInt32(kVK_ANSI_E) && desc1?.modifiers == UInt32(controlKey | optionKey | cmdKey))
        let desc2 = GlobalHotKeyManager.carbonDescriptor(for: .cmdOptShiftE)
        precondition(desc2?.keyCode == UInt32(kVK_ANSI_E) && desc2?.modifiers == UInt32(cmdKey | optionKey | shiftKey))
        let desc3 = GlobalHotKeyManager.carbonDescriptor(for: .ctrlShiftE)
        precondition(desc3?.keyCode == UInt32(kVK_ANSI_E) && desc3?.modifiers == UInt32(controlKey | shiftKey))
        precondition(GlobalHotKeyPreset.ctrlOptCmdE.displayName == "⌃⌥⌘E")
        precondition(GlobalHotKeyPreset.cmdOptShiftE.displayName == "⌥⇧⌘E")
        precondition(GlobalHotKeyPreset.ctrlShiftE.displayName == "⌃⇧E")
        precondition(GlobalHotKeyPreset.off.displayName == "Off")
        precondition(GlobalHotKeyManager.shared.apply(preset: .off) {}, "GlobalHotKeyManager.apply(.off) returns true")
        precondition(GlobalHotKeyManager.shared.apply(preset: .ctrlOptCmdE) {}, "GlobalHotKeyManager.apply returns Bool")
        precondition(!model.globalHotKeyConflict, "globalHotKeyConflict defaults to false")
        model.globalEjectHotKey = .ctrlOptCmdE
        precondition(!model.globalHotKeyConflict, "successful hotkey registration keeps globalHotKeyConflict false")
        model.globalEjectHotKey = .off
        precondition(!model.globalHotKeyConflict, "disabling global hotkey clears globalHotKeyConflict")

        // Keyboard selection helpers (moveSelection, selectDrive, syncSelection)
        let navModel = makeShowcaseModel()
        navModel.selectedWhole = nil
        precondition(navModel.selectedVolume == nil)
        navModel.moveSelection(delta: 1)
        precondition(navModel.selectedWhole == "disk4", "moving down from nil selects first drive")
        navModel.moveSelection(delta: 1)
        precondition(navModel.selectedWhole == "disk5", "moving down advances to second drive")
        navModel.moveSelection(delta: 1)
        precondition(navModel.selectedWhole == "disk6", "moving down advances to third drive")
        navModel.moveSelection(delta: 1)
        precondition(navModel.selectedWhole == "disk6", "moving down clamps safely at last drive")
        navModel.moveSelection(delta: -1)
        precondition(navModel.selectedWhole == "disk5", "moving up moves back to second drive")
        navModel.selectDrive(atIndex: 0)
        precondition(navModel.selectedWhole == "disk4" && navModel.selectedVolume?.name == "Studio NVMe")
        navModel.selectDrive(atIndex: 2)
        precondition(navModel.selectedWhole == "disk6" && navModel.selectedVolume?.name == "Project SSD")
        navModel.selectDrive(atIndex: 9)
        precondition(navModel.selectedWhole == "disk6", "out-of-range selectDrive is safe no-op")
        navModel.syncSelection()
        precondition(navModel.selectedWhole == "disk6", "syncSelection preserves existing drive")
        navModel.volumes.removeAll { $0.whole == "disk6" }
        navModel.syncSelection()
        precondition(navModel.selectedWhole == "disk4", "syncSelection falls back to first drive when selected disappears")

        // Background inventory updates do not issue navigation events, even
        // if discovery order changes or the selected drive disappears.
        let steady = makeShowcaseModel()
        let snapshot = steady.volumes
        var reveals: [String] = []
        var publications = 0
        let navigation = steady.revealDrive.sink { reveals.append($0) }
        let changes = steady.$volumes.dropFirst().sink { _ in publications += 1 }
        withExtendedLifetime((navigation, changes)) {
            steady.selectDrive(atIndex: 2)
            precondition(reveals == ["disk6"])
            for _ in 0..<50 { steady.applyVolumes(Array(snapshot.reversed())) }
            precondition(steady.volumes == snapshot && publications == 0)
            var updated = snapshot
            updated[0].availableSpace = 12345
            steady.applyVolumes(updated)
            precondition(publications == 1 && steady.volumes[0].availableSpace == 12345)
            steady.applyVolumes(updated.filter { $0.whole != "disk6" })
            precondition(steady.selectedWhole == "disk4" && reveals == ["disk6"])
            steady.applyVolumes(Array(snapshot.reversed()))
            precondition(steady.diskGroups.map(\.whole) == ["disk4", "disk5", "disk6"])
            steady.moveSelection(delta: 1)
            precondition(reveals == ["disk6", "disk5"])
            print("PASS: 50 reordered polls, capacity update and removal preserve scroll intent")
        }

        // Scroll only the test's own offscreen view. Measure the clip origin,
        // not just the model's choice of the selected row.
        do {
            let list = makeShowcaseModel()
            let sample = list.volumes[0]
            let drives: [Volume] = (20...27).map { number in
                var v = sample
                v.whole = "disk" + String(number)
                v.id = v.whole + "s1"
                v.name = "Drive " + String(number)
                return v
            }
            list.applyVolumes(drives)
            list.selectedWhole = "disk27"
            let frame = NSRect(x: 0, y: 0, width: 680, height: 525)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: MainView(model: list))
            host.frame = frame
            window.contentView = host
            func settle() {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
                host.layoutSubtreeIfNeeded()
            }
            func scrollView(in node: NSView) -> NSScrollView? {
                if let scroll = node as? NSScrollView, scroll.documentView != nil { return scroll }
                for subview in node.subviews {
                    if let found = scrollView(in: subview) { return found }
                }
                return nil
            }
            settle()
            guard let scroll = scrollView(in: host) else { fatalError("missing drive scroll view") }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 165))
            scroll.reflectScrolledClipView(scroll.contentView)
            settle()
            let before = scroll.contentView.bounds.origin.y
            precondition(before > 10, "test list should actually scroll")
            var changed = Array(drives.dropLast())
            changed[0].availableSpace = nil
            changed[0].totalCapacity = nil
            list.applyVolumes(Array(changed.reversed()))
            settle()
            let after = scroll.contentView.bounds.origin.y
            precondition(scrollView(in: host) === scroll && abs(before - after) < 1,
                         "refresh moved the scroll view from \(before) to \(after)")
            print("PASS: offscreen drive list preserved scroll offset \(after) after capacity loss and automatic reselection")
            // A fixed clip origin alone does not guarantee a stable thumb.
            // Exercise the three-drive layout with a real AppKit scroller.
            list.setLanguage(.ru)
            var three = Array(drives.prefix(3))
            three[1].readOnly = true
            three[2].readOnly = true
            three[2].partitionScheme = "FDisk_partition_scheme"
            three[2].uuid = ""
            list.ntfsReady = false
            list.ntfsConfigured = false
            list.message = L("ui.status.drives_ready", "External drives ready.")
            list.applyVolumes(three)
            settle()
            guard let bar = scroll.verticalScroller else { fatalError("missing vertical scrollbar") }
            for position in [0.0, 0.5, 1.0] {
                let range = scroll.documentView!.bounds.height - scroll.contentView.bounds.height
                precondition(range > 0, "three volumes must overflow this viewport")
                scroll.contentView.scroll(to: NSPoint(x: 0, y: range * position))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle()
                let origin = scroll.contentView.bounds.origin.y
                let height = scroll.documentView!.bounds.height
                let viewport = scroll.contentView.bounds.height
                let value = bar.doubleValue
                let proportion = bar.knobProportion
                precondition(proportion > 0 && proportion < 1, "inactive scrollbar")
                for tick in 0..<8 {
                    var sample = three
                    sample[0].availableSpace = tick.isMultiple(of: 2) ? nil : Int64(tick) * 100_000_000
                    list.refreshing = tick.isMultiple(of: 2)
                    list.applyVolumes(Array(sample.reversed()))
                    settle()
                    let delta = max(abs(origin - scroll.contentView.bounds.origin.y),
                                    abs(height - scroll.documentView!.bounds.height),
                                    abs(viewport - scroll.contentView.bounds.height))
                    precondition(scroll.verticalScroller === bar && delta < 0.5 &&
                                 abs(value - bar.doubleValue) < 0.001 &&
                                 abs(proportion - bar.knobProportion) < 0.001,
                                 "scrollbar shifted at \(position), delta \(delta), thumb \(value) -> \(bar.doubleValue), size \(proportion) -> \(bar.knobProportion)")
                }
                print("PASS: three drives, stable thumb position \(value) and size \(proportion) at \(position)")
            }
            list.setLanguage(.en)
            window.contentView = nil
        }

        // MenuBarPopoverView offscreen layout (populated & empty states, dark & light)
        let popDarkPath = tempDir.appendingPathComponent("mountbridge-uitest-popover-dark.png").path
        let popEmptyPath = tempDir.appendingPathComponent("mountbridge-uitest-popover-empty.png").path
        renderRetinaPNG(
            MenuBarPopoverView(model: model),
            size: NSSize(width: MenuBarPopoverView.popoverWidth, height: 430),
            appearance: NSAppearance(named: .darkAqua)!,
            scale: 1,
            to: popDarkPath
        )
        let emptyPopoverModel = Model()
        emptyPopoverModel.setLanguage(.en)
        emptyPopoverModel.initialized = true
        renderRetinaPNG(
            MenuBarPopoverView(model: emptyPopoverModel),
            size: NSSize(width: MenuBarPopoverView.popoverWidth, height: 240),
            appearance: NSAppearance(named: .aqua)!,
            scale: 1,
            to: popEmptyPath
        )
        _ = try? FileManager.default.removeItem(atPath: popDarkPath)
        _ = try? FileManager.default.removeItem(atPath: popEmptyPath)

        // 9. Existing reconnect & blocker release regression tests
        model.ejections["disk4"] = EjectCard(whole: "disk4", name: "Studio NVMe", message: "Safe to unplug", running: false, warning: false)
        model.clearReconnectedSuccesses(.init(volumes: model.volumes, wholes: ["disk4", "disk5", "disk6"], error: nil))
        precondition(model.ejections["disk4"] == nil, "reconnect must clear stale safe-to-unplug status")
        precondition(!model.message.contains("Safe to unplug"))

        let retained = Volume(["DeviceIdentifier": "disk8s1", "FilesystemType": "exfat", "Internal": false, "VolumeUUID": "same"], whole: "disk8")
        model.ejections["disk8"] = EjectCard(whole: "disk8", name: "HDD1", message: "Safe to unplug", running: false, warning: false, identity: retained.identity)
        model.clearReconnectedSuccesses(.init(volumes: [retained], wholes: ["disk8"], error: nil))
        precondition(model.ejections["disk8"] != nil, "unmounted USB enclosure retains successful status")
        var replacement = retained
        replacement.uuid = "new"
        model.clearReconnectedSuccesses(.init(volumes: [replacement], wholes: ["disk8"], error: nil))
        precondition(model.ejections["disk8"] == nil, "replacement clears successful status even while unmounted")

        precondition(blockerPIDs("p123\nf4\np1\npbad\np123\n") == [123])
        precondition(executableOnVolume("/Volumes/HDD1/Game/python3", mounts: ["/Volumes/HDD1"]))
        precondition(!executableOnVolume("/Volumes/HDD10/Game/python3", mounts: ["/Volumes/HDD1"]))
        precondition(!executableOnVolume("/usr/bin/python3", mounts: ["/Volumes/HDD1"]))

        // 10. Lexical drop-target matching (must never stat stalled /Volumes/MountBridge-* paths)
        do {
            let syntheticNFS = Volume([
                "DeviceIdentifier": "disk9s1",
                "VolumeName": "ArchiveNTFS",
                "FilesystemType": "nfs",
                "MountPoint": "/Volumes/MountBridge-deadbeef-0000",
                "Internal": false,
                "WritableVolume": true,
                "MountAccessKnown": true,
            ], whole: "disk9")
            let exactMatch = Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/MountBridge-deadbeef-0000"), volumes: [syntheticNFS])
            let childMatch = Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/MountBridge-deadbeef-0000/Photos/pic.jpg"), volumes: [syntheticNFS])
            let prefixMiss = Model.volumeForDroppedURL(URL(fileURLWithPath: "/Volumes/MountBridge-deadbeef-00002/other"), volumes: [syntheticNFS])
            precondition(exactMatch?.id == "disk9s1", "exact lexical drop on /Volumes/MountBridge-* must match")
            precondition(childMatch?.id == "disk9s1", "child path lexical drop must match volume")
            precondition(prefixMiss == nil, "sibling prefix path must not falsely match volume")
        }

        // 11. 1.1.2: Dismissible feedback/card notes & live EjectCard blocker + force-stop confirmation renders
        do {
            let myUID = getuid()
            let ejectModel = Model()
            ejectModel.initialized = true
            ejectModel.applyVolumes(model.volumes)
            ejectModel.reportDriveResult("File system verification passed", identity: model.volumes[0].identity, whole: model.volumes[0].whole, error: false, lifetime: 0)
            precondition(!ejectModel.message.isEmpty)
            ejectModel.dismissFeedback()
            precondition(ejectModel.message.isEmpty && !ejectModel.warning, "dismissFeedback clears top status banner")

            ejectModel.recoveryNotes[model.volumes[0].identity] = "Recoverable note"
            ejectModel.failedWriteNotes[model.volumes[0].identity] = "Recoverable note"
            ejectModel.dismissRecoveryNote(for: model.volumes[0].identity)
            precondition(ejectModel.recoveryNotes[model.volumes[0].identity] == nil && ejectModel.failedWriteNotes[model.volumes[0].identity] == nil, "dismissRecoveryNote clears stored drive card note")

            let liveBlockers: [BlockingProcess] = [
                BlockingProcess(pid: 8101, startSec: 100, startUsec: 1, uid: myUID, name: "ffmpeg", isWriting: true, isCWDOnly: false, category: .background),
                BlockingProcess(pid: 8102, startSec: 100, startUsec: 2, uid: myUID, name: "QuickTime Player", bundleID: "com.apple.QuickTimePlayerX", isWriting: false, isCWDOnly: false, category: .regularApp),
                BlockingProcess(pid: 8103, startSec: 100, startUsec: 3, uid: myUID, name: "zsh", isWriting: false, isCWDOnly: true, category: .background),
                BlockingProcess(pid: 8104, startSec: 100, startUsec: 4, uid: myUID, name: "Finder", bundleID: "com.apple.finder", isWriting: false, isCWDOnly: false, category: .protected),
                BlockingProcess(pid: 8105, startSec: 100, startUsec: 5, uid: 0, name: "mds_stores", isWriting: false, isCWDOnly: false, category: .systemDaemon),
            ]
            precondition(!liveBlockers[0].canForceStop, "active writer is excluded from the fast confirmation")
            precondition(liveBlockers[1].canForceStop && liveBlockers[2].canForceStop,
                         "reader and CWD blockers may be offered after explicit confirmation")
            precondition(!liveBlockers[3].canForceStop && !liveBlockers[4].canForceStop,
                         "Finder and Spotlight are excluded")
            ejectModel.ejections["disk4"] = EjectCard(
                whole: "disk4",
                name: "Studio NVMe",
                message: "In use by: ffmpeg (PID 8101), QuickTime Player (PID 8102), zsh (PID 8103). Retrying automatically…",
                running: true,
                warning: false,
                identity: model.volumes[0].identity,
                blockers: liveBlockers,
                mounts: ["/Volumes/Studio NVMe"],
                stoppingBlockers: false,
                confirmingForceStop: true
            )
            let renderRoot = tempDir
            for (lang, tag, appearance, width) in [
                (AppLanguage.en, "eject-card-en-light", NSAppearance.Name.aqua, CGFloat(540)),
                (AppLanguage.ru, "eject-card-ru-dark", NSAppearance.Name.darkAqua, CGFloat(540)),
                (AppLanguage.ar, "eject-card-ar-rtl", NSAppearance.Name.aqua, CGFloat(480)),
            ] {
                ejectModel.setLanguage(lang)
                let mainOut = renderRoot.appendingPathComponent("mountbridge-uitest-\(tag).png").path
                renderRetinaPNG(
                    MainView(model: ejectModel),
                    size: NSSize(width: width, height: 640),
                    appearance: NSAppearance(named: appearance)!,
                    scale: 1,
                    to: mainOut
                )
                precondition(FileManager.default.fileExists(atPath: mainOut), "rendered \(tag)")
                _ = try? FileManager.default.removeItem(atPath: mainOut)
            }
            ejectModel.setLanguage(.ru)
            let popBlockerOut = renderRoot.appendingPathComponent("mountbridge-uitest-popover-blockers.png").path
            renderRetinaPNG(
                MenuBarPopoverView(model: ejectModel),
                size: NSSize(width: MenuBarPopoverView.popoverWidth, height: 520),
                appearance: NSAppearance(named: .darkAqua)!,
                scale: 1,
                to: popBlockerOut
            )
            precondition(FileManager.default.fileExists(atPath: popBlockerOut), "rendered popover with blockers")
            _ = try? FileManager.default.removeItem(atPath: popBlockerOut)
            ejectModel.setLanguage(.en)
        }

        print("PASS: UI render, EN/RU localization, per-disk busy locking, Onboarding, Settings, Eject All, blocker control & reconnect checks")
    }
}
