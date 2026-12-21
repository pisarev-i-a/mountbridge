// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

private func formatBlockerDiagnostic(
    whole: String,
    fallbackMounts: [String],
    failure: CommandResult
) -> String {
    let inv = Inventory.read(timeout: 10)
    let live = Array(Set(
        inv.volumes.filter { $0.whole == whole && $0.mounted }.map(\.mount)
        + (inv.mountsByWhole[whole] ?? [])
    ))
    let mounts = live.isEmpty ? fallbackMounts : live
    return blockerSummary(mounts, failure)
}

extension Model {
    func formatDisk(_ plan: FormatPlan, confirmedDiskID: String, acknowledged: Bool) {
        let whole = plan.target.whole
        guard !quitting, !isDiskBusy(whole) else {
            report(L("ui.msg.operation_in_progress", "Wait for the current operation on this drive to finish."), error: true)
            return
        }
        let writerReady = ntfsReady
        busyWholes.insert(whole)
        formattingWholes.insert(whole)
        formattingRunning = true
        formatProgress = L("format_ui.step1", "Step 1/4: Preparing and verifying safety of %@…", whole)
        formatResult = nil
        let oldIdentities = Set(volumes.filter { $0.whole == whole }.map(\.identity))
        let mountsAtStart = volumes.filter { $0.whole == whole && $0.mounted }.map(\.mount)
        suppressed.formUnion(oldIdentities)
        mountQueue.forget(oldIdentities)
        for id in oldIdentities {
            resolvedVolumeFS.removeValue(forKey: id)
            healthReports.removeValue(forKey: id)
            rescueResults.removeValue(forKey: id)
            recoveryNotes.removeValue(forKey: id)
            failedWriteNotes.removeValue(forKey: id)
        }
        ejections.removeValue(forKey: whole)

        diskOpQueue.async {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: L("format_ui.activity_reason", "Formatting external drive")
            )
            defer { ProcessInfo.processInfo.endActivity(activity) }

            let invBefore = Inventory.read(timeout: 10)
            let initialMounts = Array(Set(mountsAtStart + (invBefore.mountsByWhole[whole] ?? [])))

            var formatEnv = FormatEnvironment()
            let baseUnmount = formatEnv.unmountLocalNTFS
            formatEnv.unmountLocalNTFS = { sibling in
                var reply = baseUnmount(sibling)
                let failedCmd = CommandResult(code: 1, text: reply.message)
                if !reply.ok && (reply.retryable == true || busyResult(failedCmd)) {
                    let mounts = Array(Set([sibling.mount].filter { !$0.isEmpty } + initialMounts))
                    let diag = formatBlockerDiagnostic(whole: whole, fallbackMounts: mounts, failure: failedCmd)
                    if !diag.isEmpty && !reply.message.contains(diag) {
                        reply.message += "\n" + diag
                    }
                }
                return reply
            }
            let baseNativeErase = formatEnv.runNativeErase
            formatEnv.runNativeErase = { formatPlan, log, prog in
                var res = baseNativeErase(formatPlan, log, prog)
                if busyResult(res) {
                    let diag = formatBlockerDiagnostic(whole: whole, fallbackMounts: initialMounts, failure: res)
                    if !diag.isEmpty && !res.text.contains(diag) {
                        res.text += "\n" + diag
                    }
                }
                return res
            }
            let baseNTFSFormat = formatEnv.runPrivilegedNTFSFormat
            formatEnv.runPrivilegedNTFSFormat = { formatPlan, log, prog in
                var res = baseNTFSFormat(formatPlan, log, prog)
                if busyResult(res) {
                    let diag = formatBlockerDiagnostic(whole: whole, fallbackMounts: initialMounts, failure: res)
                    if !diag.isEmpty && !res.text.contains(diag) {
                        res.text += "\n" + diag
                    }
                }
                return res
            }

            var finalResult = performDiskFormat(
                plan,
                confirmedDiskID: confirmedDiskID,
                acknowledged: acknowledged,
                environment: formatEnv
            ) { text in
                DispatchQueue.main.async { self.formatProgress = text }
            }

            var mountReplyOut: Reply? = nil
            var mountedVolIdentity: String? = nil

            if finalResult.ok && plan.format == .ntfs && !self.quitting {
                DispatchQueue.main.async {
                    self.formatProgress = L("format_ui.step3", "Step 3/4: Waiting for macOS to recognize the new NTFS volume…")
                }
                let targetPart = finalResult.formattedVolumeID
                var discovered: Volume? = nil
                var probedWithReadOnlyMount = false
                for attempt in 0..<15 {
                    if self.quitting { break }
                    let inv = Inventory.read(timeout: 10)
                    if let v = inv.volumes.first(where: { vol in
                        vol.whole == whole && vol.ntfs && (targetPart == nil || vol.id == targetPart)
                    }) {
                        discovered = v
                        break
                    }
                    if attempt == 1 && !probedWithReadOnlyMount, let part = targetPart, validDevice(part) {
                        probedWithReadOnlyMount = true
                        let probeArgs = writerReady
                            ? ["mount", "readOnly", "nobrowse", part]
                            : ["mount", "readOnly", part]
                        _ = run("/usr/sbin/diskutil", probeArgs, timeout: 15)
                    }
                    Thread.sleep(forTimeInterval: 1.0)
                }
                if let newVolume = discovered, !self.quitting {
                    mountedVolIdentity = newVolume.identity
                    if writerReady {
                        DispatchQueue.main.async {
                            self.formatProgress = L("format_ui.step4", "Step 4/4: Mounting \"%@\" for reading and writing…", newVolume.name)
                        }
                        let mountReply = mountNTFSWithHandoff(newVolume) { text in
                            DispatchQueue.main.async {
                                self.formatProgress = text
                            }
                        }
                        mountReplyOut = mountReply
                        if mountReply.ok {
                            finalResult.message = L(
                                "format_ui.ntfs_mounted_ok",
                                "Drive \"%@\" (%@) was formatted as NTFS, verified for safety, and mounted for reading and writing.",
                                newVolume.name,
                                newVolume.id
                            )
                        } else {
                            finalResult.message += L("format_ui.ntfs_mount_note", "\nNTFS mount: %@", mountReply.message)
                        }
                    } else if !newVolume.mounted {
                        let mountReply = mountNative(newVolume, readOnly: true)
                        mountReplyOut = mountReply
                        if !mountReply.ok {
                            finalResult.message += L("format_ui.ntfs_mount_note", "\nNTFS mount: %@", mountReply.message)
                        }
                    }
                }
            }

            let freshInventory = self.quitting ? nil : Inventory.read(timeout: 10)
            DispatchQueue.main.async {
                if let freshInventory, freshInventory.error == nil {
                    self.applyVolumes(freshInventory.volumes)
                }
                if let mountReply = mountReplyOut {
                    if let newVolume = self.volumes.first(where: { $0.identity == mountedVolIdentity }) {
                        self.recordPermission(mountReply, for: newVolume)
                    } else if mountReply.permissionRequired == true {
                        self.ntfsPermissionRequired = true
                        self.ntfsReady = false
                    }
                    if let id = mountedVolIdentity {
                        if !mountReply.ok {
                            self.recoveryNotes[id] = mountReply.message
                            if writerReady {
                                self.failedWriteNotes[id] = mountReply.message
                            }
                        } else {
                            self.recoveryNotes.removeValue(forKey: id)
                            self.failedWriteNotes.removeValue(forKey: id)
                        }
                        self.mountQueue.recordExternalAttempt(id, reply: mountReply, now: ProcessInfo.processInfo.systemUptime)
                    }
                }
                self.formattingWholes.remove(whole)
                self.busyWholes.remove(whole)
                self.suppressed.subtract(oldIdentities)
                self.formattingRunning = !self.formattingWholes.isEmpty
                self.formatResult = finalResult
                self.formatProgress = finalResult.message
                self.reportDriveResult(
                    finalResult.message,
                    identity: mountedVolIdentity,
                    whole: whole,
                    error: !finalResult.ok && !finalResult.cancelled
                )
                if !finalResult.cancelled {
                    NotificationManager.send(
                        id: "format-\(whole)-\(UUID().uuidString)",
                        title: finalResult.ok
                            ? L("ui.notif.format_ok.title", "Drive Formatted")
                            : L("ui.notif.format_fail.title", "Formatting Failed"),
                        body: finalResult.message
                    )
                }
                if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
                if !self.quitting { self.refresh(userInitiated: false) }
            }
        }
    }
}

private struct ConfirmationCheckboxToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(alignment: .top, spacing: 8) {
                ZStack {
                    if configuration.isOn {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(.tint)
                    } else {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(colorScheme == .dark ? Color(nsColor: .controlBackgroundColor) : Color(nsColor: .textBackgroundColor))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(
                                        colorScheme == .dark ? Color.white.opacity(0.55) : Color.black.opacity(0.45),
                                        lineWidth: 1.25
                                    )
                            )
                    }
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 15, height: 15)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 0.5, x: 0, y: 0.5)
                .padding(.top, 1)
                .accessibilityHidden(true)

                configuration.label
                    .foregroundStyle(.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

struct FormatView: View {
    @ObservedObject var model: Model
    let whole: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var target: FormatTarget?
    @State private var loadingTarget: Bool
    @State private var labelText: String
    @State private var selectedFormat: DiskFormatKind = .ntfs
    @State private var selectedScheme: PartitionScheme = .gpt
    @State private var acknowledged = false
    @State private var confirmText = ""
    @State private var initialSessions: Set<String>
    @State private var initialMediaName: String
    @State private var driveChanged = false
    @State private var copiedServicePath = false
    private let staticPreview: Bool
    private let isDeveloperIDSignedOverride: Bool?

    init(
        model: Model,
        whole: String,
        initialTarget: FormatTarget? = nil,
        initialLabel: String = "Archive",
        initialFormat: DiskFormatKind = .ntfs,
        isDeveloperIDSignedOverride: Bool? = nil
    ) {
        self.model = model
        self.whole = whole
        self.staticPreview = initialTarget != nil
        self.isDeveloperIDSignedOverride = isDeveloperIDSignedOverride
        _target = State(initialValue: initialTarget)
        _loadingTarget = State(initialValue: initialTarget == nil)
        _labelText = State(initialValue: initialLabel)
        _selectedFormat = State(initialValue: initialFormat)
        if let initialTarget {
            _initialSessions = State(initialValue: Set(initialTarget.siblings.map(\.mediaSession).filter { !$0.isEmpty }))
            _initialMediaName = State(initialValue: initialTarget.mediaName)
        } else {
            let initialVols = model.volumes.filter { $0.whole == whole }
            _initialSessions = State(initialValue: Set(initialVols.map(\.mediaSession).filter { !$0.isEmpty }))
            _initialMediaName = State(initialValue: initialVols.first(where: { !$0.mediaName.isEmpty })?.mediaName ?? "")
        }
    }

    private var schemes: [PartitionScheme] {
        allowedSchemes(for: selectedFormat, diskSize: target?.totalSize ?? 0)
    }
    private var labelCheck: LabelValidation {
        validateDiskLabel(labelText, format: selectedFormat)
    }
    private var diskStillPresent: Bool {
        if staticPreview { return true }
        return model.volumes.contains { $0.whole == whole }
    }
    private var targetIssue: String? {
        if driveChanged {
            return L("format.error.disk_changed", "The drive changed after opening the format sheet. Close the sheet and select the drive again.")
        }
        guard let target else { return L("format_ui.target_missing", "Physical disk %@ was not found or is unavailable.", whole) }
        if !diskStillPresent { return L("format_ui.target_disconnected", "Disk %@ was disconnected. Close this window and select the drive again.", whole) }
        return validFormatTarget(target)
    }
    private var confirmMatches: Bool {
        confirmText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == whole.lowercased()
    }
    private var isFormattingThisDisk: Bool {
        model.formattingWholes.contains(whole)
    }
    private var usesHelperForNTFSFormat: Bool {
        model.ntfsConfigured
    }
    private var usesHelperWithoutPassword: Bool {
        model.ntfsConfigured && (isDeveloperIDSignedOverride ?? AppIdentity.isDeveloperIDSigned)
    }
    private var promptsForSystemPassword: Bool {
        selectedFormat == .ntfs && !usesHelperWithoutPassword
    }
    var eraseButtonTitle: String {
        promptsForSystemPassword
            ? L("format_ui.button_erase_auth", "Erase & Format…")
            : L("format_ui.button_erase", "Erase & Format")
    }
    var fdaRevealTargetURL: URL {
        let targetService = model.formatResult?.permissionTargetService ?? usesHelperForNTFSFormat
        return targetService ? resolvedServiceAppURL() : Bundle.main.bundleURL
    }
    var fdaRevealButtonTitle: String {
        let targetService = model.formatResult?.permissionTargetService ?? usesHelperForNTFSFormat
        return targetService
            ? L("ui.button.reveal_service", "Reveal Service")
            : L("format_ui.button_reveal_app", "Reveal MountBridge")
    }
    private var disabledReason: String? {
        if model.isDiskBusy(whole) { return L("format_ui.disabled_busy", "Wait for the current operation on this drive to finish.") }
        if let issue = targetIssue { return issue }
        if !labelCheck.ok { return labelCheck.error }
        if !acknowledged { return L("format_ui.disabled_ack", "Confirm that you want to erase all data on the drive.") }
        if !confirmMatches { return L("format_ui.disabled_confirm", "Type \"%@\" to enable formatting.", whole) }
        return nil
    }
    private var canStart: Bool {
        disabledReason == nil && target != nil && schemes.contains(selectedScheme)
    }
    private var mountedResultVolume: Volume? {
        guard let res = model.formatResult, res.ok else { return nil }
        if let part = res.formattedVolumeID {
            return model.volumes.first { $0.whole == whole && $0.id == part && $0.mounted }
        }
        return model.volumes.first { $0.whole == whole && $0.mounted }
    }

    @ViewBuilder
    private func formatResultPrimaryButtons(_ result: FormatResult) -> some View {
        if result.ok, let v = mountedResultVolume {
            Button(L("format_ui.button_open_drive", "Open Drive")) { model.open(v) }
                .fixedSize()
        }
        if result.permissionRequired {
            Button(copiedServicePath
                   ? L("ui.button.copied", "Copied")
                   : L("ui.button.copy_path", "Copy Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(fdaRevealTargetURL.path, forType: .string)
                copiedServicePath = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    copiedServicePath = false
                }
            }
            .fixedSize()
            Button(fdaRevealButtonTitle) {
                NSWorkspace.shared.activateFileViewerSelecting([fdaRevealTargetURL])
            }
            .fixedSize()
            Button(L("format_ui.button_open_fda", "Open Full Disk Access")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private func formatResultLogButtons(_ result: FormatResult) -> some View {
        if let logPath = result.logPath {
            Button(L("format_ui.button_open_log", "Open Log")) {
                NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
            }
            .fixedSize()
            Button(L("format_ui.button_reveal_log", "Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: logPath)])
            }
            .fixedSize()
        }
    }

    var body: some View {
        let _ = model.languageVersion
        VStack(alignment: .leading, spacing: 0) {
            // Pinned Header
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 26))
                    .foregroundStyle(.teal)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("format_ui.title", "Format External Drive"))
                        .font(.title2.bold())
                    if let target {
                        Text("\(target.displayName) · \(ByteCountFormatter.string(fromByteCount: target.totalSize, countStyle: .decimal)) · \(target.whole)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(whole)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let result = model.formatResult {
                        let resultTint: Color = result.ok ? .teal : .orange
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 7) {
                                Image(systemName: result.ok ? "checkmark.seal.fill" : result.cancelled ? "info.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(resultTint)
                                    .accessibilityHidden(true)
                                Text(
                                    result.ok
                                        ? L("format_ui.result_ok", "Formatting Complete")
                                        : result.cancelled
                                            ? L("format_ui.result_cancelled", "Formatting Cancelled")
                                            : L("format_ui.result_failed", "Formatting Failed")
                                )
                                .foregroundStyle(.primary)
                            }
                            .font(.headline)
                            Text(result.message)
                                .font(.callout)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    formatResultPrimaryButtons(result)
                                    formatResultLogButtons(result)
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    if (result.ok && mountedResultVolume != nil) || result.permissionRequired {
                                        HStack(spacing: 8) {
                                            formatResultPrimaryButtons(result)
                                        }
                                    }
                                    if result.logPath != nil {
                                        HStack(spacing: 8) {
                                            formatResultLogButtons(result)
                                        }
                                    }
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    formatResultPrimaryButtons(result)
                                    formatResultLogButtons(result)
                                }
                            }
                            .controlSize(.small)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(resultTint.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: resultTint))
                    }

                    if isFormattingThisDisk {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(L("format_ui.running_title", "Formatting in Progress…")).font(.headline)
                            }
                            Text(model.formatProgress)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(L("format_ui.running_warning", "Do not unplug the cable or quit MountBridge until formatting completes."))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.teal.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: .teal))
                    } else if model.formatResult?.ok == true {
                        EmptyView()
                    } else if loadingTarget {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L("format_ui.loading", "Inspecting physical disk %@…", whole))
                        }
                        .padding(.vertical, 20)
                    } else if let target, targetIssue == nil {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 7) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                Text(L("format_ui.warn_title", "Entire physical disk %@ will be erased", target.whole))
                                    .foregroundStyle(.primary)
                            }
                            .font(.headline)
                            Text(L("format_ui.warn_body", "A single clean partition will be created across the entire drive. All existing partitions and data on %@ will be permanently erased:", target.displayName))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(target.siblings) { sibling in
                                let fsLabel = (sibling.fs.uppercased() == "EXFAT" || sibling.label.uppercased() == "EXFAT") ? "exFAT" : sibling.label
                                Text("• \(sibling.name) (\(fsLabel) · \(ByteCountFormatter.string(fromByteCount: sibling.size, countStyle: .decimal)) · \(sibling.id))")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: .orange))

                        VStack(alignment: .leading, spacing: 9) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(L("format_ui.field_label", "Volume Name")).font(.headline)
                                TextField(L("format_ui.field_label_placeholder", "e.g. Archive"), text: $labelText)
                                    .textFieldStyle(.roundedBorder)
                                if let err = labelCheck.error {
                                    HStack(spacing: 5) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                            .accessibilityHidden(true)
                                        Text(err)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                    }
                                } else {
                                    Text(selectedFormat.labelHint).font(.caption).foregroundStyle(.secondary)
                                }
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text(L("format_ui.field_fs", "Filesystem")).font(.headline)
                                Picker(L("format_ui.field_fs", "Filesystem"), selection: $selectedFormat) {
                                    ForEach(DiskFormatKind.allCases) { kind in
                                        Text(kind.title).tag(kind)
                                    }
                                }
                                .id(model.languageVersion)
                                .labelsHidden()
                                .onChange(of: selectedFormat) { _, _ in
                                    if !schemes.contains(selectedScheme) { selectedScheme = .gpt }
                                }
                                Text(selectedFormat.subtitle).font(.caption).foregroundStyle(.secondary)
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text(L("format_ui.field_scheme", "Partition Scheme")).font(.headline)
                                Picker(L("format_ui.field_scheme", "Partition Scheme"), selection: $selectedScheme) {
                                    ForEach(schemes) { scheme in
                                        Text(scheme.title).tag(scheme)
                                    }
                                }
                                .id(model.languageVersion)
                                .labelsHidden()
                                .pickerStyle(.segmented)
                                Text(selectedScheme.subtitle).font(.caption).foregroundStyle(.secondary)
                            }

                            Text(
                                selectedFormat == .ntfs
                                    ? (usesHelperWithoutPassword
                                        ? L("format_ui.ntfs_note_helper", "Creates a clean, verified NTFS volume via the MountBridge background service and automatically mounts it for reading and writing — no extra password prompt needed.")
                                        : L("format_ui.ntfs_note_admin", "Creates a clean, verified NTFS volume and mounts it automatically. macOS will ask for your administrator password."))
                                    : L("format_ui.native_note", "Formatted directly using built-in macOS disk tools without an administrator password prompt.")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                            if selectedFormat == .ntfs {
                                DisclosureGroup(L("ui.disclosure.technical_details", "Technical Details")) {
                                    Text(L("format_ui.ntfs_tech_details", "Uses bundled mkntfs (quick format, 4 KB cluster size, aligned partition) followed by ntfs-preflight structural verification."))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.top, 4)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }

                            if selectedFormat == .ntfs && !model.ntfsReady {
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: "info.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .padding(.top, 1)
                                        .accessibilityHidden(true)
                                    Text(L("format_ui.ntfs_not_ready_warn", "The NTFS write service is not active yet: after formatting, the volume will open read-only until NTFS setup is completed."))
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12))

                        VStack(alignment: .leading, spacing: 8) {
                            Toggle(isOn: $acknowledged) {
                                Text(L("format_ui.ack_toggle", "I understand that all partitions and data on %@ (%@) will be permanently erased", target.displayName, target.whole))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .toggleStyle(ConfirmationCheckboxToggleStyle())
                            .tint(.red)
                            HStack(spacing: 8) {
                                Text(L("format_ui.confirm_prompt", "Type %@ to confirm:", target.whole))
                                    .font(.callout)
                                TextField(L("format_ui.confirm_placeholder", "Enter %@", target.whole), text: $confirmText)
                                    .font(.body.monospaced())
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 160)
                                    .accessibilityLabel(L("format_ui.confirm_prompt", "Type %@ to confirm:", target.whole))
                                if confirmMatches {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.teal)
                                        .accessibilityLabel(L("ui.button.done", "Done"))
                                }
                            }
                            if let reason = disabledReason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.red.opacity(colorScheme == .dark ? 0.09 : 0.055))
                            }
                        )
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: .red))
                    } else {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(targetIssue ?? L("format_ui.prepare_failed", "Could not prepare the drive for formatting."))
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: .orange))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            // Pinned Bottom Footer
            HStack {
                Button(model.formatResult?.ok == true ? L("ui.button.done", "Done") : L("ui.button.close", "Close")) {
                    dismiss()
                }
                .disabled(isFormattingThisDisk)
                .keyboardShortcut(.cancelAction)

                Spacer()

                if let target, targetIssue == nil, !isFormattingThisDisk, model.formatResult?.ok != true {
                    Button(eraseButtonTitle) {
                        let plan = FormatPlan(
                            target: target,
                            format: selectedFormat,
                            scheme: selectedScheme,
                            label: labelCheck.sanitized
                        )
                        model.formatDisk(plan, confirmedDiskID: confirmText, acknowledged: acknowledged)
                        acknowledged = false
                        confirmText = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!canStart)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 520, idealWidth: 560, maxWidth: 680, minHeight: 520, idealHeight: 680, maxHeight: 780)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
        .interactiveDismissDisabled(isFormattingThisDisk)
        .onAppear {
            if !staticPreview {
                model.formatResult = nil
            }
            guard target == nil else { return }
            loadingTarget = true
            DispatchQueue.global(qos: .userInitiated).async {
                let resolved = resolveFormatTarget(whole: whole)
                DispatchQueue.main.async {
                    self.target = resolved
                    self.loadingTarget = false
                    if let resolved {
                        let resolvedSessions = Set(resolved.siblings.map(\.mediaSession).filter { !$0.isEmpty })
                        if !self.initialSessions.isEmpty,
                           !resolvedSessions.isEmpty,
                           resolvedSessions != self.initialSessions {
                            self.driveChanged = true
                        } else if !self.initialMediaName.isEmpty,
                                  !resolved.mediaName.isEmpty,
                                  resolved.mediaName != self.initialMediaName {
                            self.driveChanged = true
                        } else {
                            if self.initialSessions.isEmpty {
                                self.initialSessions = resolvedSessions
                            }
                            if self.initialMediaName.isEmpty {
                                self.initialMediaName = resolved.mediaName
                            }
                        }
                        if let first = resolved.siblings.first, !first.name.isEmpty, first.name != first.id, first.name != whole {
                            let check = validateDiskLabel(first.name, format: self.selectedFormat)
                            if check.ok { self.labelText = check.sanitized }
                        }
                    }
                }
            }
        }
        .onChange(of: model.volumes) { _, newVolumes in
            guard !staticPreview, !isFormattingThisDisk, model.formatResult?.ok != true else { return }
            let currentForWhole = newVolumes.filter { $0.whole == whole }
            if currentForWhole.isEmpty {
                driveChanged = true
                return
            }
            let currentSessions = Set(currentForWhole.map(\.mediaSession).filter { !$0.isEmpty })
            if !initialSessions.isEmpty && currentSessions != initialSessions {
                driveChanged = true
                return
            }
            let currentMediaName = currentForWhole.first(where: { !$0.mediaName.isEmpty })?.mediaName ?? ""
            if !initialMediaName.isEmpty && !currentMediaName.isEmpty && currentMediaName != initialMediaName {
                driveChanged = true
            }
        }
    }
}
