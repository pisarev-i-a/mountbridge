// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

@main struct MaintenanceUITests {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let savedLang = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLang }
        L10n.overrideLanguage = .en

        let model = Model()
        let volume = Volume([
            "DeviceIdentifier": "disk12s1",
            "VolumeName": "Family Archive",
            "FilesystemType": "exfat",
            "Internal": false,
            "MountPoint": "/Volumes/Archive",
            "VolumeUUID": "fixture",
            "WritableVolume": true,
            "MountAccessKnown": true,
        ], whole: "disk12")
        model.volumes = [volume]
        model.healthReports[volume.identity] = maintenanceOutcome(
            volume,
            result: .init(code: 1, text: "The volume was found corrupt and needs to be repaired.")
        )

        // Verify per-disk busy & maintenance concurrency isolation:
        // running rescue on disk99 must NOT lock disk12 or flip hasUninterruptibleOperation.
        model.busyWholes.insert("disk99")
        model.maintenanceActiveWholes.insert("disk99")
        let disk99Rescue = EjectCancellation()
        model.rescueTokensByWhole["disk99"] = disk99Rescue
        precondition(!model.isDiskBusy("disk12"), "unrelated disk99 must not lock disk12 maintenance")
        precondition(!model.isMaintenanceRunning(for: "disk12"), "disk99 maintenance must not show as active on disk12")
        precondition(model.isMaintenanceRunning(for: "disk99"), "disk99 maintenance must report active")
        precondition(!model.hasUninterruptibleOperation, "cancellable rescue alone must not mark uninterruptible")
        model.maintenanceWholes.insert("disk99")
        precondition(model.hasUninterruptibleOperation, "verify/repair in maintenanceWholes must mark uninterruptible even when rescueToken exists")
        model.maintenanceWholes.remove("disk99")
        model.rescueTokensByWhole.removeValue(forKey: "disk99")
        model.maintenanceActiveWholes.remove("disk99")
        model.busyWholes.remove("disk99")

        // Verify top rescue banner renders cleanly alongside health report.
        model.rescueResults[volume.identity] = RescueResult(
            completed: 3,
            failed: 0,
            cancelled: false,
            folder: FileManager.default.temporaryDirectory,
            message: "Completed copying 3 of 3 selected items. Failed: 0."
        )

        var windows = [NSWindow]()
        let prefix = CommandLine.arguments.count > 1
            ? CommandLine.arguments[1]
            : FileManager.default.temporaryDirectory.appendingPathComponent("mountbridge-maint-ui").path

        func render(_ suffix: String, _ action: String? = nil, appearance: NSAppearance.Name = .aqua,
                    using model: Model, volume: Volume) {
            let appAppearance = NSAppearance(named: appearance)!
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: volume.hasLegacyExport ? 380 : 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = appAppearance
            windows.append(window)
            let view = NSHostingView(rootView: MaintenanceView(model: model, volume: volume, initialAction: action))
            view.appearance = appAppearance
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            appAppearance.performAsCurrentDrawingAppearance {
                view.cacheDisplay(in: view.bounds, to: bitmap)
            }
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: prefix + suffix + ".png"))
        }

        render("-choices", nil, appearance: .aqua, using: model, volume: volume)
        render("-choices-dark", nil, appearance: .darkAqua, using: model, volume: volume)
        render("-repair", "repair", appearance: .aqua, using: model, volume: volume)

        let ntfs = Model()
        var fixture = Volume([
            "DeviceIdentifier": "disk999s2", "VolumeName": "Archive", "FilesystemType": "ntfs",
            "Internal": false, "PartitionScheme": "GUID_partition_scheme",
            "VolumeUUID": "22222222-3333-4444-5555-666666666666", "DiskPilotExport": true
        ], whole: "disk999")
        precondition(model.maintenancePresentation(volume).button == "Check & Repair…")
        precondition(model.maintenancePresentation(volume).title == "Check & Repair")
        precondition(ntfs.maintenancePresentation(fixture).button == "Drive Diagnostics…")
        var unsupported = fixture
        unsupported.diskPilotExport = false
        unsupported.fs = "ext4"
        precondition(!ntfs.maintenancePresentation(unsupported).supportsRepair)
        precondition(ntfs.maintenancePresentation(unsupported).title == "Drive Diagnostics")
        ntfs.applyVolumes([fixture])
        ntfs.healthReports[fixture.identity] = diskPilotConflictReport(fixture)
        precondition(!ntfs.hasEjectableDrives)
        ntfs.ejectAll()
        precondition(!ntfs.busy)
        ntfs.ntfsReady = true
        L10n.overrideLanguage = .ru
        render("-conflict", using: ntfs, volume: fixture)
        fixture.diskPilotExport = false
        ntfs.applyVolumes([fixture])
        precondition(ntfs.healthReports[fixture.identity] == nil && ntfs.hasEjectableDrives)
        ntfs.healthReports[fixture.identity] = overview(fixture, info: [:])
        let diagnostics = ntfs.maintenancePresentation(fixture)
        precondition(diagnostics.button == "Диагностика…" && diagnostics.title == "Диагностика диска")
        ntfs.checkFilesystem(fixture, repair: true, acknowledged: true)
        precondition(!ntfs.busy && !ntfs.maintenanceRunning)
        render("-ntfs", "repair", using: ntfs, volume: fixture)
        fixture.mount = "/Volumes/Fixture"
        fixture.readOnly = true
        fixture.accessKnown = true
        ntfs.applyVolumes([fixture])
        precondition(ntfs.healthReports[fixture.identity] == nil)
        ntfs.healthReports[fixture.identity] = overview(fixture, info: [:])
        render("-ntfs-mounted", appearance: .darkAqua, using: ntfs, volume: fixture)
        precondition(!ntfs.busy)
        L10n.overrideLanguage = .en

        // Verify disconnected drive keeps cached rescue & health reports renderable cleanly
        let disconnectWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
        windows.append(disconnectWindow)
        let disconnectView = NSHostingView(rootView: MaintenanceView(model: model, volume: volume))
        disconnectWindow.contentView = disconnectView
        disconnectView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        model.volumes = []
        model.healthReports.removeAll()
        model.rescueResults.removeAll()
        disconnectView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        // 1.1.2: Successful verify/repair clears stale recoveryNotes & verifyToken never marks uninterruptible
        do {
            let cleanModel = Model()
            cleanModel.volumes = [volume]
            cleanModel.recoveryNotes[volume.identity] = "Old failure note"
            let verifyToken = EjectCancellation()
            cleanModel.busyWholes.insert(volume.whole)
            cleanModel.maintenanceActiveWholes.insert(volume.whole)
            cleanModel.verifyTokensByWhole[volume.whole] = verifyToken
            precondition(!cleanModel.hasUninterruptibleOperation, "cancellable read-only verification must not mark uninterruptible")
            precondition(cleanModel.verifyToken(for: volume.whole) === verifyToken, "verifyToken exposed for Stop Verification button")
            cleanModel.verifyTokensByWhole.removeValue(forKey: volume.whole)
            cleanModel.maintenanceActiveWholes.remove(volume.whole)
            cleanModel.busyWholes.remove(volume.whole)

            let verifiedReport = maintenanceOutcome(volume, result: CommandResult(code: 0, text: "OK"))
            cleanModel.applyFilesystemReport(verifiedReport, for: volume)
            precondition(cleanModel.recoveryNotes[volume.identity] == nil, "successful verification clears stale orange card note")
            precondition(!cleanModel.warning && cleanModel.message == verifiedReport.title, "successful verification sets non-warning feedback")

            let stoppedReport = HealthReport(
                identity: volume.identity,
                kind: .overview,
                title: L("maintenance.outcome.cancelled.title", "Verification stopped"),
                detail: L("maintenance.outcome.cancelled.detail", "Stopped"),
                recommendation: L("maintenance.outcome.cancelled.rec", "Retry"),
                cancelled: true
            )
            cleanModel.applyFilesystemReport(stoppedReport, for: volume)
            precondition(cleanModel.recoveryNotes[volume.identity] == nil && !cleanModel.warning, "cancelled verification never leaves an orange warning note")

            let damagedReport = maintenanceOutcome(volume, result: CommandResult(code: 1, text: "The volume was found corrupt and needs to be repaired."))
            cleanModel.applyFilesystemReport(damagedReport, for: volume)
            precondition(cleanModel.recoveryNotes[volume.identity] == damagedReport.title && cleanModel.warning, "real corruption still surfaces card note and warning")
            cleanModel.diskDisappeared(volume.whole)
            precondition(cleanModel.message.isEmpty && !cleanModel.warning && cleanModel.recoveryNotes[volume.identity] == nil, "disconnecting drive clears drive-scoped maintenance banner and note")
        }

        precondition(!model.maintenanceRunning && !model.busy, "rendering recommendations must not repair a disk")
        print("PASS: MaintenanceView renders adaptively with top rescue banner, cached disconnect preservation, cancellable verify, note cleanup, per-disk locking & zero disk ops")
    }
}
