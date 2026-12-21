// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// Keep the action, menu and sheet consistent with the operations available
/// on this volume, including filesystems identified by the quick check.
struct MaintenancePresentation {
    let volume: Volume?
    var supportsRepair: Bool { volume.map(repairSupported) == true }
    var button: String {
        supportsRepair ? L("ui.button.maintenance", "Check & Repair…")
            : L("ui.button.drive_diagnostics", "Drive Diagnostics…")
    }
    var title: String {
        supportsRepair ? L("maintenance_ui.title", "Check & Repair")
            : L("maintenance_ui.drive_diagnostics", "Drive Diagnostics")
    }
    var symbol: String { supportsRepair ? "cross.case" : "waveform.path.ecg" }
    var help: String {
        if volume?.hasLegacyExport == true {
            return L("maintenance.legacy.detail", "This is a connection conflict. No NTFS errors have been confirmed.")
        }
        return supportsRepair
            ? L("ui.help.maintenance", "Check health, repair filesystem, or rescue readable files")
            : L("maintenance_ui.action_quick_check_desc", "Inspects mount status, filesystem, access mode, and S.M.A.R.T. health without modifying data.")
    }
}

extension Model {
    func maintenancePresentation(_ volume: Volume?) -> MaintenancePresentation {
        var resolved = volume
        if let v = volume, v.fs.isEmpty, let fs = resolvedVolumeFS[v.identity] {
            resolved?.fs = fs
        }
        return MaintenancePresentation(volume: resolved)
    }

    func isMaintenanceRunning(for whole: String) -> Bool {
        maintenanceActiveWholes.contains(whole)
    }

    func maintenanceProgressText(for whole: String) -> String {
        maintenanceProgressByWhole[whole] ?? ""
    }

    func rescueToken(for whole: String) -> EjectCancellation? {
        rescueTokensByWhole[whole]
    }

    func verifyToken(for whole: String) -> EjectCancellation? {
        verifyTokensByWhole[whole]
    }

    func maintenanceWork(
        _ volume: Volume,
        title: String,
        mutatingDisk: Bool = false,
        rescueCancellation: EjectCancellation? = nil,
        verifyCancellation: EjectCancellation? = nil,
        work: @escaping (@escaping (String) -> Void) -> Void
    ) {
        let whole = volume.whole
        guard !quitting, !isDiskBusy(whole) else {
            report(L("ui.msg.operation_in_progress", "Wait for the current operation on this drive to finish."), error: true)
            return
        }
        guard let latest = volumes.first(where: { $0.identity == volume.identity }) else {
            report(L("maintenance_ui.volume_gone", "This drive connection is no longer available. Close this window and select the drive again."), error: true)
            return
        }
        guard !latest.hasLegacyExport, !volume.hasLegacyExport else {
            report(diskPilotConflictMessage, error: true)
            return
        }
        busyWholes.insert(whole)
        maintenanceActiveWholes.insert(whole)
        maintenanceProgressByWhole[whole] = title
        if let rescueCancellation {
            rescueTokensByWhole[whole] = rescueCancellation
        }
        if let verifyCancellation {
            verifyTokensByWhole[whole] = verifyCancellation
        }
        if mutatingDisk {
            maintenanceWholes.insert(whole)
            mountQueue.forget(Set(volumes.filter { $0.whole == whole }.map(\.identity)))
        }
        diskOpQueue.async {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: L("maintenance_ui.activity_reason", "Checking drive or saving readable files")
            )
            defer { ProcessInfo.processInfo.endActivity(activity) }
            work { text in
                DispatchQueue.main.async { self.maintenanceProgressByWhole[whole] = text }
            }
            DispatchQueue.main.async {
                if rescueCancellation != nil {
                    self.rescueTokensByWhole.removeValue(forKey: whole)
                }
                if verifyCancellation != nil {
                    self.verifyTokensByWhole.removeValue(forKey: whole)
                }
                self.maintenanceProgressByWhole.removeValue(forKey: whole)
                self.maintenanceActiveWholes.remove(whole)
                self.busyWholes.remove(whole)
                if mutatingDisk { self.maintenanceWholes.remove(whole) }
                self.refresh(userInitiated: false)
            }
        }
    }

    func quickHealth(_ volume: Volume) {
        let issue = recoveryNotes[volume.identity] ?? ""
        let previous = healthReports[volume.identity]
        maintenanceWork(volume, title: L("maintenance_ui.progress_info", "Inspecting available drive health info…"), mutatingDisk: false) { progress in
            let report: HealthReport
            let current = validatedVolume(volume)
            if let current, current.hasLegacyExport {
                report = diskPilotConflictReport(current)
            } else if let previous, previous.kind == .hardwareRisk {
                report = previous
            } else if let current, current.hasConnectionIssue {
                report = overview(current, info: [:])
            } else if let current, let info = plist(["info", "-plist", current.whole], timeout: 10) {
                let enriched: Volume
                if current.fs.isEmpty && !current.unpartitionedPlaceholder {
                    enriched = enrichFilesystemType(current, volumeInfo: plist(["info", "-plist", current.id], timeout: 10))
                } else {
                    enriched = current
                }
                if !enriched.fs.isEmpty && current.fs.isEmpty {
                    let discoveredFS = enriched.fs
                    DispatchQueue.main.async { self.resolvedVolumeFS[volume.identity] = discoveredFS }
                }
                report = overview(enriched, info: info, issue: issue)
            } else {
                report = HealthReport(
                    identity: volume.identity,
                    kind: .uncertain,
                    title: L("maintenance_ui.unavailable_title", "Drive unavailable for inspection"),
                    detail: L("maintenance_ui.unavailable_detail", "Connection state could not be confirmed."),
                    recommendation: L("maintenance_ui.unavailable_rec", "Refresh the list. If the drive disconnects or makes unusual noises, stop using it.")
                )
            }
            progress(report.title)
            let snapshot = current
            DispatchQueue.main.async {
                guard let latest = self.volumes.first(where: { $0.identity == volume.identity }) else { return }
                if let snapshot, latest.hasLegacyExport != snapshot.hasLegacyExport ||
                    (snapshot.ntfs && latest.accessLabel != snapshot.accessLabel) { return }
                self.healthReports[volume.identity] = report
            }
        }
    }

    func checkFilesystem(_ volume: Volume, repair: Bool, acknowledged: Bool) {
        guard let current = volumes.first(where: { $0.identity == volume.identity }),
              maintenancePresentation(current).supportsRepair, repairSupported(volume) else { return }
        let approval = healthReports[volume.identity]
        let title = repair
            ? L("maintenance_ui.progress_prep_repair", "Preparing filesystem repair…")
            : L("maintenance_ui.progress_prep_verify", "Preparing filesystem verification…")
        let verifyCancellation = repair ? nil : EjectCancellation()
        maintenanceWork(
            volume,
            title: title,
            mutatingDisk: repair,
            verifyCancellation: verifyCancellation
        ) { progress in
            let report = maintainVolume(
                volume,
                repair: repair,
                approval: approval,
                acknowledged: acknowledged,
                cancellation: verifyCancellation,
                progress: progress
            )
            progress(report.title)
            DispatchQueue.main.async {
                self.applyFilesystemReport(report, for: volume)
            }
        }
    }

    /// Applies the finished verification/repair report without sticking stale
    /// warning banners onto healthy or cancelled drives.
    func applyFilesystemReport(_ report: HealthReport, for volume: Volume) {
        let isPreflightBlock = report.kind == .blocked && report.logPath == nil
        if isPreflightBlock,
           let existing = healthReports[volume.identity],
           existing.kind == .needsRepair {
            // Keep prior .needsRepair report and its verification logPath accessible;
            // surface the pre-flight block reason cleanly.
            recoveryNotes[volume.identity] = report.detail
            reportDriveResult(report.detail, identity: volume.identity, whole: volume.whole, error: true)
            return
        }

        healthReports[volume.identity] = report
        if report.kind == .verified || report.kind == .repaired {
            recoveryNotes.removeValue(forKey: volume.identity)
            reportDriveResult(report.title, identity: volume.identity, whole: volume.whole, error: false)
        } else if report.cancelled == true {
            reportDriveResult(report.title, identity: volume.identity, whole: volume.whole, error: false)
        } else {
            recoveryNotes[volume.identity] = report.title
            reportDriveResult(report.title, identity: volume.identity, whole: volume.whole, error: true)
        }
    }

    func chooseRescue(_ volume: Volume) {
        guard !isDiskBusy(volume.whole), let current = volumes.first(where: { $0.identity == volume.identity && $0.mounted }) else {
            report(L("maintenance_ui.rescue_mount_first", "Mount the volume for reading first."), error: true)
            return
        }
        guard !current.hasLegacyExport, !volume.hasLegacyExport else {
            report(diskPilotConflictMessage, error: true)
            return
        }
        if let advice = current.connectionAdvice ?? volume.connectionAdvice {
            report(advice, error: true)
            return
        }
        let picker = NSOpenPanel()
        picker.title = L("maintenance_ui.rescue_pick_files_title", "Select the most important readable files")
        picker.prompt = L("maintenance_ui.rescue_pick_files_prompt", "Select Files")
        picker.directoryURL = URL(fileURLWithPath: current.mount, isDirectory: true)
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = true
        picker.resolvesAliases = false
        guard picker.runModal() == .OK else { return }
        let sources = picker.urls

        let destination = NSOpenPanel()
        destination.title = L("maintenance_ui.rescue_pick_dest_title", "Destination folder on Mac or another physical drive")
        destination.prompt = L("maintenance_ui.rescue_pick_dest_prompt", "Save Here")
        destination.canChooseFiles = false
        destination.canChooseDirectories = true
        destination.canCreateDirectories = true
        guard destination.runModal() == .OK, let folder = destination.url else { return }

        guard !isDiskBusy(volume.whole) else {
            report(L("ui.msg.operation_in_progress", "Wait for the current operation on this drive to finish."), error: true)
            return
        }
        let token = EjectCancellation()
        rescueResults.removeValue(forKey: volume.identity)
        maintenanceWork(
            volume,
            title: L("maintenance_ui.rescue_preparing", "Preparing file copy…"),
            mutatingDisk: false,
            rescueCancellation: token
        ) { progress in
            let result = rescueFiles(sources, from: volume, to: folder, cancellation: token, progress: progress)
            progress(result.message)
            DispatchQueue.main.async {
                self.rescueResults[volume.identity] = result
                self.reportDriveResult(
                    result.message,
                    identity: volume.identity,
                    whole: volume.whole,
                    error: result.failed > 0 || result.cancelled
                )
            }
        }
    }
}

func healthAccent(_ kind: HealthKind) -> Color {
    switch kind {
    case .hardwareRisk: return .red
    case .needsRepair, .blocked, .uncertain: return .orange
    case .verified, .repaired: return .teal
    case .overview, .unsupported: return .secondary
    }
}

func healthIcon(_ kind: HealthKind) -> String {
    switch kind {
    case .hardwareRisk: return "exclamationmark.octagon.fill"
    case .needsRepair, .blocked, .uncertain: return "exclamationmark.triangle.fill"
    case .verified, .repaired: return "checkmark.shield.fill"
    case .overview, .unsupported: return "info.circle"
    }
}

struct MaintenanceView: View {
    @ObservedObject var model: Model
    let volume: Volume
    @Environment(\.dismiss) private var dismiss
    @State private var action: String? = nil
    @State private var acknowledged = false
    @State private var cachedReport: HealthReport? = nil
    @State private var cachedRescue: RescueResult? = nil
    @State private var stoppingRescue = false
    @State private var stoppingVerify = false
    @State private var blockers: [String] = []
    @State private var blockerScan = 0

    init(model: Model, volume: Volume, initialAction: String? = nil) {
        self.model = model
        self.volume = volume
        _action = State(initialValue: initialAction)
        _cachedReport = State(initialValue: model.healthReports[volume.identity])
        _cachedRescue = State(initialValue: model.rescueResults[volume.identity])
    }

    private var current: Volume? { model.volumes.first { $0.identity == volume.identity } }
    private var presentation: MaintenancePresentation { model.maintenancePresentation(current ?? volume) }
    private var active: Volume { presentation.volume ?? volume }
    private var report: HealthReport? { model.healthReports[volume.identity] ?? cachedReport }
    private var rescue: RescueResult? { model.rescueResults[volume.identity] ?? cachedRescue }
    private var diskBusy: Bool { model.isDiskBusy(volume.whole) }
    private var maintenanceActive: Bool { model.isMaintenanceRunning(for: volume.whole) }
    private var conflict: Bool { current?.hasLegacyExport == true && !maintenanceActive }
    private var available: Bool { current?.hasLegacyExport == false && !diskBusy }

    private var conflictPanel: some View {
        let snapshot = active
        let diagnosis = diskPilotConflictReport(snapshot)
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Label(diagnosis.title, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.headline)
                Text(diagnosis.detail)
                if !blockers.isEmpty {
                    Divider()
                    Text(L("eject.blockers.using", "In use by: %@.", blockers.joined(separator: ", ")))
                        .font(.callout)
                        .textSelection(.enabled)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: .orange))
            Text(diagnosis.recommendation)
            HStack {
                Button {
                    blockerScan += 1
                    model.refresh(userInitiated: true)
                } label: {
                    Label(L("ui.menu.refresh_list", "Refresh Drives"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.refreshing || diskBusy)
                if model.refreshing { ProgressView().controlSize(.small) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .task(id: blockerScan) {
            let names = await Task.detached(priority: .utility) {
                legacyWorkingDirectoryBlockers(snapshot)
            }.value
            guard !Task.isCancelled, conflict else { return }
            blockers = names
        }
    }

    @ViewBuilder
    private var verifyWorkflowButton: some View {
        Button {
            action = "verify"
        } label: {
            Label(L("maintenance_ui.action_verify", "Verify Filesystem…"), systemImage: "checkmark.shield")
        }
        .disabled(!available || !repairSupported(active) || report?.kind == .hardwareRisk)
    }

    @ViewBuilder
    private func repairWorkflowButton(repairAllowed: Bool) -> some View {
        let canRepair = available && repairSupported(active) && repairAllowed
        if repairAllowed {
            Button {
                action = "repair"
                acknowledged = false
            } label: {
                Label(L("maintenance_ui.action_repair", "Repair Detected Errors…"), systemImage: "wrench.and.screwdriver")
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(!canRepair)
        } else {
            Button {
                action = "repair"
                acknowledged = false
            } label: {
                Label(L("maintenance_ui.action_repair", "Repair Detected Errors…"), systemImage: "wrench.and.screwdriver")
            }
            .disabled(true)
        }
    }

    var body: some View {
        let _ = model.languageVersion
        VStack(alignment: .leading, spacing: 0) {
            // Pinned Header
            HStack(spacing: 12) {
                Image(systemName: presentation.supportsRepair ? "cross.case.fill" : presentation.symbol)
                    .font(.system(size: 24))
                    .foregroundStyle(.teal)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.title)
                        .font(.title2.bold())
                    let activeFSLabel = (active.fs.uppercased() == "EXFAT" || active.label.uppercased() == "EXFAT") ? "exFAT" : active.label
                    Text("\(active.name) · \(activeFSLabel) · \(active.id)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 15)
            .padding(.bottom, 11)

            Divider()

            maintenanceContent

            Divider()

            // Pinned Bottom Footer
            HStack {
                if !conflict {
                    Button(L("ui.button.disk_utility", "Disk Utility")) {
                        model.utility()
                    }
                    .disabled(maintenanceActive)
                }
                Spacer()
                Button(L("ui.button.close", "Close")) {
                    dismiss()
                }
                .disabled(maintenanceActive)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 520, idealWidth: 580, maxWidth: 680, minHeight: conflict ? 320 : 460, idealHeight: conflict ? 380 : 600, maxHeight: 780)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
        .interactiveDismissDisabled(maintenanceActive)
        .onAppear {
            if let existingReport = model.healthReports[volume.identity] {
                cachedReport = existingReport
            }
            if let existingRescue = model.rescueResults[volume.identity] {
                cachedRescue = existingRescue
            }
            if report == nil && available {
                model.quickHealth(active)
            }
        }
        .onChange(of: current?.hasLegacyExport) { _, flag in
            guard let flag else { return }
            action = nil
            acknowledged = false
            blockers = []
            cachedReport = model.healthReports[volume.identity]
            if !flag && available && cachedReport == nil { model.quickHealth(active) }
        }
        .onChange(of: current?.accessLabel) { was, now in
            guard active.ntfs, was != nil, now != nil, available, model.healthReports[volume.identity] == nil else { return }
            cachedReport = nil
            model.quickHealth(active)
        }
        .onChange(of: model.healthReports[volume.identity]) { _, newReport in
            if let newReport {
                cachedReport = newReport
            } else if current != nil {
                cachedReport = nil
            }
        }
        .onChange(of: model.rescueResults[volume.identity]) { _, newRescue in
            if let newRescue {
                cachedRescue = newRescue
            }
        }
        .onChange(of: maintenanceActive) { _, isActive in
            if !isActive {
                stoppingRescue = false
                stoppingVerify = false
            }
        }
    }

    @ViewBuilder
    private var maintenanceContent: some View {
        if conflict {
            ScrollView { conflictPanel }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // Rescue Result Banner — pinned at TOP for immediate visibility!
                    if let rescue {
                        let rescueWarn = rescue.failed > 0 || rescue.cancelled
                        let rescueTint: Color = rescueWarn ? .orange : .teal
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 7) {
                                Image(systemName: rescueWarn ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                    .foregroundStyle(rescueTint)
                                    .accessibilityHidden(true)
                                Text(
                                    rescueWarn
                                        ? L("maintenance_ui.rescue_banner_title_warn", "File Rescue Completed with Notes")
                                        : L("maintenance_ui.rescue_banner_title_ok", "Readable Files Saved")
                                )
                                .foregroundStyle(.primary)
                            }
                            .font(.headline)

                            Text(rescue.message)
                                .font(.callout)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)

                            if let folder = rescue.folder {
                                Button(L("maintenance_ui.open_saved_files", "Open Saved Files & Report")) {
                                    NSWorkspace.shared.open(folder)
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(rescueTint.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: rescueTint))
                    }

                    if let report {
                        let accent = healthAccent(report.kind)
                        let bannerTint = accent == .secondary ? Color.teal : accent
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 7) {
                                Image(systemName: healthIcon(report.kind))
                                    .foregroundStyle(bannerTint)
                                    .accessibilityHidden(true)
                                Text(report.title)
                                    .foregroundStyle(.primary)
                            }
                            .font(.headline)
                            Text(report.detail)
                                .font(.callout)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            if !active.ntfs || report.kind != .overview {
                                Text(report.recommendation)
                                    .font(.callout.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(L("maintenance_ui.checked_at", "Checked: %@", report.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Locale(identifier: L10n.resolvedLanguageCode)))))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack {
                                if let log = report.logPath {
                                    Button(L("maintenance_ui.open_verify_log", "Open Verification Report")) {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: log))
                                    }
                                }
                                if let log = report.repairLogPath {
                                    Button(L("maintenance_ui.open_repair_log", "Open Repair Report")) {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: log))
                                    }
                                }
                            }
                            .controlSize(.small)
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(bannerTint.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: bannerTint))
                    }

                    if let note = model.recoveryNotes[volume.identity],
                       !note.isEmpty,
                       note != report?.title,
                       !(report?.detail.contains(note) ?? false) {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(note)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if current == nil {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(L("maintenance_ui.volume_gone", "This drive connection is no longer available. Close this window and select the drive again."))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if diskBusy && !maintenanceActive {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "clock.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(L("maintenance_ui.disk_busy", "Another operation is currently running on this drive; checks are temporarily unavailable."))
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if maintenanceActive {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(L("maintenance_ui.running_title", "Operation in Progress…")).font(.headline)
                            }
                            Text(model.maintenanceProgressText(for: volume.whole))
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            if let token = model.rescueToken(for: volume.whole) {
                                HStack(spacing: 8) {
                                    Button(L("maintenance_ui.stop_copy", "Stop Copying")) {
                                        stoppingRescue = true
                                        token.cancel()
                                    }
                                    .disabled(stoppingRescue || token.cancelled)
                                    if stoppingRescue || token.cancelled {
                                        ProgressView().controlSize(.mini)
                                        Text(L("rescue.stopped.partial", "Current item may have been copied partially."))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } else if let token = model.verifyToken(for: volume.whole) {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Button(L("maintenance_ui.stop_verify", "Stop Verification")) {
                                            stoppingVerify = true
                                            token.cancel()
                                        }
                                        .disabled(stoppingVerify || token.cancelled)
                                        if stoppingVerify || token.cancelled {
                                            ProgressView().controlSize(.mini)
                                            Text(L("maintenance.progress.stopping", "Stopping verification…"))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(L("maintenance_ui.verifying_hint", "Read-only verification may take several minutes on large drives and can be safely stopped anytime."))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } else if presentation.supportsRepair {
                                Text(L("maintenance_ui.repairing_hint", "Repair may take several minutes. Do not unplug the drive until macOS finishes."))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.teal.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: .teal))
                    } else if let action, available, presentation.supportsRepair, report?.kind != .hardwareRisk {
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            let repairCurrentlyAllowed = report?.isRepairAllowed(at: context.date) == true
                            VStack(alignment: .leading, spacing: 12) {
                                Text(
                                    action == "repair"
                                        ? L("maintenance_ui.confirm_repair_title", "Repair filesystem on \"%@\"?", active.name)
                                        : L("maintenance_ui.confirm_verify_title", "Verify filesystem on \"%@\"?", active.name)
                                )
                                .font(.headline)

                                Text(L("maintenance_ui.confirm_disconnect_note", "The volume may temporarily unmount and interrupt file access. Save your work and close apps using this drive."))
                                    .fixedSize(horizontal: false, vertical: true)

                                if active.fs.lowercased() == "apfs" {
                                    Text(L("maintenance_ui.confirm_apfs_note", "For APFS, macOS also checks or repairs the shared container, which may briefly affect other volumes inside it."))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if action == "repair" {
                                    HStack(alignment: .top, spacing: 7) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.orange)
                                            .padding(.top, 1)
                                            .accessibilityHidden(true)
                                        Text(L("maintenance_ui.confirm_repair_risk", "Repair modifies filesystem metadata. Damaged entries may be removed or relocated, which can make further data recovery harder."))
                                            .foregroundStyle(.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    if report?.mediaReadOnly == true {
                                        HStack(alignment: .top, spacing: 7) {
                                            Image(systemName: "lock.fill")
                                                .foregroundStyle(.orange)
                                                .padding(.top, 1)
                                                .accessibilityHidden(true)
                                            Text(L("maintenance.blocked.read_only", "Media is write-protected or writable status was not confirmed. Repair was not started."))
                                                .font(.callout)
                                                .foregroundStyle(.primary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    } else if !repairCurrentlyAllowed {
                                        HStack(alignment: .top, spacing: 7) {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .foregroundStyle(.orange)
                                                .padding(.top, 1)
                                                .accessibilityHidden(true)
                                            Text(L10n.tr("maintenance_ui.stale_verify", fallback: "Verification result expired. Run filesystem verification again before repairing."))
                                                .font(.callout)
                                                .foregroundStyle(.primary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Toggle(isOn: $acknowledged) {
                                        Text(L("maintenance_ui.confirm_repair_toggle", "My important data is backed up, or I accept the risk of data loss"))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .disabled(!repairCurrentlyAllowed)
                                }
                                HStack {
                                    Button(L("maintenance_ui.button_back", "Back")) {
                                        self.action = nil
                                        acknowledged = false
                                    }
                                    Spacer()
                                    Button(
                                        action == "repair"
                                            ? L("maintenance_ui.button_start_repair", "Start Repair")
                                            : L("maintenance_ui.button_start_verify", "Start Verification")
                                    ) {
                                        model.checkFilesystem(active, repair: action == "repair", acknowledged: acknowledged)
                                        self.action = nil
                                        acknowledged = false
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(action == "repair" ? .orange : .teal)
                                    .disabled(!available || (action == "repair" && (!acknowledged || !repairCurrentlyAllowed)))
                                }
                            }
                            .padding(14)
                            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: .orange))
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(L("maintenance_ui.section_next_step", "Choose Next Step")).font(.headline)

                            Button {
                                model.quickHealth(active)
                            } label: {
                                Label(L("maintenance_ui.action_quick_check", "Quick Health Check"), systemImage: "waveform.path.ecg")
                            }
                            .disabled(!available)
                            Text(L("maintenance_ui.action_quick_check_desc", "Inspects mount status, filesystem, access mode, and S.M.A.R.T. health without modifying data."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Divider()

                            if current?.mounted == true {
                                Button {
                                    model.chooseRescue(active)
                                } label: {
                                    Label(L("maintenance_ui.action_rescue", "Save Readable Files…"), systemImage: "doc.on.doc")
                                }
                                .disabled(!available || current?.hasConnectionIssue == true)
                                Text(L("maintenance_ui.action_rescue_desc", "Copy important files safely to your Mac or another physical drive. Creates a new folder and logs any unreadable items."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if current != nil && active.canMount {
                                Button(L("maintenance_ui.action_mount_ro", "Mount Read-Only")) {
                                    model.mount(active, readOnly: true)
                                }
                                .disabled(!available)
                            }

                            if active.ntfs {
                                if model.ntfsReady, available, active.canMount, report?.kind == .overview,
                                   (active.mounted && active.readOnly && active.accessKnown ||
                                    !active.mounted && model.ntfsPreferences.mode(active) != .readOnly) {
                                    Button {
                                        model.mount(active, readOnly: false)
                                    } label: {
                                        Label(L("ui.button.enable_write", "Enable Write"), systemImage: "pencil.circle")
                                    }
                                }
                                if let report, report.kind == .overview {
                                    Divider()
                                    DisclosureGroup(L("maintenance.ntfs.title", "NTFS: check and repair filesystem on Windows")) {
                                        Text(report.recommendation)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .padding(.top, 6)
                                    }
                                    .font(.callout)
                                }
                            } else if repairSupported(active) {
                                Divider()
                                filesystemActions
                            }
                        }
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12))

                        DisclosureGroup(L("maintenance_ui.disclosure_data_loss", "Deleted files, unreadable drive, or clicking noises?")) {
                            Text(L("maintenance_ui.disclosure_data_loss_body", "Do not write new data to the affected drive or run repair before backing up important files. File rescue copies readable files only; it cannot recover deleted files or failed sectors. For physical hardware failure, contact a recovery lab. Formatting is not recovery."))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.top, 8)
                        }
                        .font(.callout)

                        if active.ntfs && model.guardLogExists {
                            DisclosureGroup(L("ui.disclosure.technical_details", "Technical Details")) {
                                HStack {
                                    Button(L("ui.button.open_guard_log", "Open Guard Log")) {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: "/Library/Logs/MountBridge/guard.log"))
                                    }
                                    .controlSize(.small)
                                    Spacer()
                                }
                                .padding(.top, 6)
                            }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var filesystemActions: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let repairAllowed = report?.isRepairAllowed(at: context.date) == true
            VStack(alignment: .leading, spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        verifyWorkflowButton
                            .fixedSize(horizontal: true, vertical: false)
                        repairWorkflowButton(repairAllowed: repairAllowed)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        verifyWorkflowButton
                        repairWorkflowButton(repairAllowed: repairAllowed)
                    }
                }
                Text(L("maintenance_ui.action_repair_desc", "Repair unlocks after verification finds errors, and automatically re-verifies afterward. NTFS and Linux drives should be repaired on Windows or Linux."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if report?.mediaReadOnly == true {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text(L("maintenance.blocked.read_only", "Media is write-protected or writable status was not confirmed. Repair was not started."))
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if report?.kind == .needsRepair && !repairAllowed {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text(L10n.tr("maintenance_ui.stale_verify", fallback: "Verification result expired. Run filesystem verification again before repairing."))
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
