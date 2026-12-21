// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

enum HealthKind: String, Codable {
    case overview, verified, repaired, needsRepair, blocked, hardwareRisk, unsupported, uncertain
}

struct HealthReport: Codable, Equatable {
    var identity: String
    var kind: HealthKind
    var title: String
    var detail: String
    var recommendation: String
    var date = Date()
    var logPath: String? = nil
    var repairLogPath: String? = nil
    var mediaReadOnly: Bool? = nil
    var cancelled: Bool? = nil

    var repairAllowed: Bool {
        isRepairAllowed()
    }

    func isRepairAllowed(at now: Date = Date()) -> Bool {
        kind == .needsRepair && mediaReadOnly != true && cancelled != true && now.timeIntervalSince(date) < 600
    }
}

func repairSupported(_ v: Volume) -> Bool {
    !v.hasLegacyExport && !v.internalDisk && !v.locked && !v.ntfs
        && ["apfs", "hfs", "exfat", "msdos"].contains(v.fs.lowercased())
}

/// A stale export can fail even while the current native read-only mount
/// works. Do not infer a filesystem or hardware diagnosis from that conflict.
func diskPilotConflictReport(_ v: Volume) -> HealthReport {
    HealthReport(
        identity: v.identity,
        kind: .blocked,
        title: L("maintenance.legacy.title", "DiskPilot connection is blocking this volume"),
        detail: L("maintenance.legacy.detail", "This is a connection conflict. No NTFS errors have been confirmed."),
        recommendation: L("maintenance.legacy.rec", "Close open files and safely eject the drive in DiskPilot. If DiskPilot is gone, save your work and restart your Mac. Then refresh the drive list.")
    )
}

func hardwareFailing(_ info: [String: Any]) -> Bool {
    ["failing", "failed"].contains((info["SMARTStatus"] as? String ?? "").lowercased())
}

func localizedSMARTStatus(_ raw: String?) -> String {
    let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    switch trimmed.lowercased() {
    case "failing":
        return L("maintenance.smart.status.failing", "Failing")
    case "failed":
        return L("maintenance.smart.status.failed", "Failed")
    case "", "not supported":
        return L("maintenance.smart.status.unsupported", "Not Supported")
    default:
        return trimmed
    }
}

func overview(_ v: Volume, info: [String: Any], issue: String = "") -> HealthReport {
    if v.hasLegacyExport { return diskPilotConflictReport(v) }
    let rawSmart = info["SMARTStatus"] as? String
    let smart = rawSmart ?? "Not Supported"
    let localizedSmart = localizedSMARTStatus(rawSmart)
    if hardwareFailing(info) {
        return HealthReport(
            identity: v.identity,
            kind: .hardwareRisk,
            title: L("maintenance.smart.failing.title", "Drive reports hardware failure"),
            detail: L("maintenance.smart.failing.detail", "S.M.A.R.T.: %@. Software repair cannot fix physical hardware damage.", localizedSmart),
            recommendation: L("maintenance.smart.failing.rec", "Back up important data first. If you hear clicking, see disconnects, or get read errors, stop using the drive and contact a data recovery specialist.")
        )
    }
    if v.locked {
        return HealthReport(
            identity: v.identity,
            kind: .blocked,
            title: L("maintenance.locked.title", "Volume is locked"),
            detail: L("maintenance.locked.detail", "A password or recovery key is required first."),
            recommendation: L("maintenance.locked.rec", "Unlock the volume in Disk Utility. MountBridge never stores your password.")
        )
    }

    let smartDetail = smart.lowercased() == "verified"
        ? L("maintenance.smart.verified", "S.M.A.R.T. reports no failure; this does not rule out all hardware defects.")
        : L("maintenance.smart.unavailable", "S.M.A.R.T. is unavailable: hardware health could not be determined.")

    if v.unpartitionedPlaceholder {
        let model = v.mediaName.isEmpty
            ? L("maintenance.unpartitioned.model_fallback", "external drive")
            : v.mediaName
        return HealthReport(
            identity: v.identity,
            kind: .unsupported,
            title: L("maintenance.unpartitioned.title", "No data partitions on drive"),
            detail: L("maintenance.unpartitioned.detail", "Physical disk %@ (%@). %@", v.whole, model, smartDetail),
            recommendation: L("maintenance.unpartitioned.rec", "If this drive held important data, do not format it—use data recovery tools first. For a blank or new drive, choose Format… in MountBridge.")
        )
    }

    if let advice = v.connectionAdvice {
        return HealthReport(
            identity: v.identity, kind: .uncertain,
            title: "NTFS · " + v.accessLabel, detail: advice, recommendation: smartDetail
        )
    }

    if v.ntfs {
        var extra = [String]()
        if !v.schemeLabel.isEmpty {
            extra.append(L("maintenance.ntfs.scheme", "scheme %@", v.schemeLabel))
        }
        if v.mounted && v.accessKnown && !v.readOnly && isValidNTFSMountPath(v.mount, for: v) {
            extra.append(L("maintenance.ntfs.bridge", "MountBridge NTFS write access active"))
        }
        extra.append(smartDetail)
        let detail = extra.joined(separator: ". ")
            + (issue.isEmpty ? "" : L("maintenance.overview.last_event", "\nLatest event: %@", issue))
        return HealthReport(
            identity: v.identity,
            kind: .overview,
            title: "NTFS · " + v.accessLabel,
            detail: detail,
            recommendation: L("maintenance.ntfs.rec", "MountBridge automatically replays pending Windows journals (with an undo journal) and clears empty damaged journals. If chkdsk is required, hibernation is active, or structural errors exist, back up readable files and run chkdsk on Windows.")
        )
    }

    if !repairSupported(v) {
        return HealthReport(
            identity: v.identity,
            kind: .unsupported,
            title: L("maintenance.unsupported.title", "This format requires another tool"),
            detail: L("maintenance.unsupported.detail", "Format: %@. %@", v.label, smartDetail),
            recommendation: L("maintenance.unsupported.rec", "For a Linux partition, use Linux and its native filesystem checker. If files are missing, work on an image copy first.")
        )
    }

    let isWriteProtected = (info["WritableMedia"] as? Bool) == false
    let writeProtectedNote = isWriteProtected
        ? "\n" + L("maintenance.blocked.read_only", "Media is write-protected or writable status was not confirmed. Repair was not started.")
        : ""
    let detail = L("maintenance.overview.detail", "%@ · %@. %@", v.label, v.accessLabel, smartDetail)
        + writeProtectedNote
        + (issue.isEmpty ? "" : L("maintenance.overview.last_event", "\nLatest event: %@", issue))
    return HealthReport(
        identity: v.identity,
        kind: .overview,
        title: L("maintenance.overview.title", "Quick health check complete"),
        detail: detail,
        recommendation: L("maintenance.overview.rec", "Filesystem structure and disk surface have not been checked yet. If files are readable, back up important data first, then run a filesystem check."),
        mediaReadOnly: isWriteProtected ? true : nil
    )
}

/// Disk repair must never be killed by the generic command timeout. Keep an on-disk
/// transcript and wait for macOS; cancellation is supported only by read-only
/// verification and file copy operations (never by repair).
func maintenanceCommand(
    _ path: String,
    _ args: [String],
    log: URL,
    cancel: EjectCancellation? = nil,
    progress: (String) -> Void
) -> CommandResult {
    if cancel?.cancelled == true {
        return CommandResult(code: -15, text: "")
    }
    let writeFD = createExclusiveFile(at: log, mode: 0o600)
    guard writeFD >= 0 else {
        return CommandResult(code: -1, text: L("maintenance.error.create_log", "Failed to create operation log."))
    }
    let output = FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
    defer { try? output.close() }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "HOME": NSHomeDirectory(),
    ]
    process.standardOutput = output
    process.standardError = output

    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    do {
        try process.run()
    } catch {
        return CommandResult(code: -1, text: error.localizedDescription)
    }

    let readFD = Darwin.open(log.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    let reader: FileHandle? = readFD >= 0 ? FileHandle(fileDescriptor: readFD, closeOnDealloc: true) : nil
    defer { try? reader?.close() }

    var tail = Data()
    var requestedStop = false
    var stopTime: Date? = nil
    while done.wait(timeout: .now() + 0.4) == .timedOut {
        if cancel?.cancelled == true {
            if !requestedStop {
                requestedStop = true
                stopTime = Date()
                progress(L("maintenance.progress.stopping", "Stopping verification…"))
                if process.isRunning { process.terminate() }
            } else if let t = stopTime, Date().timeIntervalSince(t) >= 5.0, process.isRunning {
                // Only read-only verification and copy operations pass a non-nil cancel token; diskutil repair never does.
                kill(process.processIdentifier, SIGKILL)
                stopTime = nil
            }
        }
        if let chunk = try? reader?.read(upToCount: 8192), !chunk.isEmpty {
            tail.append(chunk)
            tail = Data(tail.suffix(16384))
            let preview = decodeUTF8Tail(tail.suffix(2000))
            progress(preview.isEmpty ? L("maintenance.progress.running", "Operation in progress…") : preview)
        }
    }

    if let end = try? reader?.seekToEnd() {
        try? reader?.seek(toOffset: end > 16384 ? end - 16384 : 0)
        if let rest = try? reader?.read(upToCount: 16384) {
            tail = rest
        }
    }
    return CommandResult(code: process.terminationStatus, text: decodeUTF8Tail(tail))
}

func maintenanceLog(_ name: String) -> URL? {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MountBridge")
    do {
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    } catch {
        return nil
    }
    return dir.appendingPathComponent(name + "-" + UUID().uuidString + ".log")
}

func enrichFilesystemType(_ v: Volume, volumeInfo: [String: Any]?) -> Volume {
    guard v.fs.isEmpty, !v.unpartitionedPlaceholder, let volumeInfo else { return v }
    var enriched = v
    if let fs = volumeInfo["FilesystemType"] as? String, !fs.isEmpty {
        enriched.fs = fs
    }
    if enriched.name == enriched.id,
       let volName = volumeInfo["VolumeName"] as? String,
       !volName.isEmpty {
        enriched.name = volName
    }
    return enriched
}

struct MaintenanceEnvironment {
    var validate: (Volume) -> Volume?
    var info: (Volume) -> [String: Any]?
    var volumeInfo: (Volume) -> [String: Any]?
    var command: ([String], URL, (String) -> Void) -> CommandResult
    var cancellableCommand: (([String], URL, EjectCancellation?, (String) -> Void) -> CommandResult)?
    var makeLog: (String) -> URL?

    init(
        validate: @escaping (Volume) -> Volume? = validatedVolume,
        info: @escaping (Volume) -> [String: Any]? = { plist(["info", "-plist", $0.whole], timeout: 10) },
        volumeInfo: @escaping (Volume) -> [String: Any]? = { plist(["info", "-plist", $0.id], timeout: 10) },
        command: (([String], URL, (String) -> Void) -> CommandResult)? = nil,
        cancellableCommand: (([String], URL, EjectCancellation?, (String) -> Void) -> CommandResult)? = nil,
        makeLog: @escaping (String) -> URL? = maintenanceLog
    ) {
        self.validate = validate
        self.info = info
        self.volumeInfo = volumeInfo
        if let command {
            self.command = command
            self.cancellableCommand = cancellableCommand
        } else {
            self.command = { maintenanceCommand("/usr/sbin/diskutil", $0, log: $1, progress: $2) }
            self.cancellableCommand = cancellableCommand ?? {
                maintenanceCommand("/usr/sbin/diskutil", $0, log: $1, cancel: $2, progress: $3)
            }
        }
        self.makeLog = makeLog
    }
}

func maintenanceOutcome(_ v: Volume, result: CommandResult, repaired: Bool = false) -> HealthReport {
    if v.hasLegacyExport { return diskPilotConflictReport(v) }
    let text = result.text.lowercased()
    if result.timedOut {
        return HealthReport(
            identity: v.identity,
            kind: .uncertain,
            title: L("maintenance.outcome.timeout.title", "Operation outcome unknown"),
            detail: explain(result),
            recommendation: L("maintenance.outcome.timeout.rec", "Do not disconnect the drive. Wait for the system operation to complete and refresh the list.")
        )
    }
    if text.contains("i/o error") || text.contains("input/output") {
        return HealthReport(
            identity: v.identity,
            kind: .hardwareRisk,
            title: L("maintenance.outcome.io.title", "I/O errors detected"),
            detail: String(result.text.suffix(3000)),
            recommendation: L("maintenance.outcome.io.rec", "Rescue important data first. This may indicate a failing drive, cable, or power supply. Stop reading if errors persist; automatic repair is disabled.")
        )
    }
    if result.code == 0 {
        return HealthReport(
            identity: v.identity,
            kind: repaired ? .repaired : .verified,
            title: repaired
                ? L("maintenance.outcome.repaired.title", "Repair complete; re-verification passed")
                : L("maintenance.outcome.verified.title", "Filesystem verification passed"),
            detail: L("maintenance.outcome.ok.detail", "macOS completed verification without errors. This does not test every file or the entire disk surface."),
            recommendation: L("maintenance.outcome.ok.rec", "Open important files to verify their contents and keep a backup.")
        )
    }
    if busyResult(result) || ["permission denied", "operation not permitted", "not permitted", "not authorized", "must be root", "read-only file system"].contains(where: text.contains) {
        return HealthReport(
            identity: v.identity,
            kind: .blocked,
            title: L("maintenance.outcome.blocked.title", "Verification or repair did not run"),
            detail: explain(result),
            recommendation: L("maintenance.outcome.blocked.rec", "Close open files on the drive. If macOS requires ownership or administrator rights, use Disk Utility. Repair will not retry automatically.")
        )
    }

    let damaged = [
        "corrupt",
        "needs to be repaired",
        "was found corrupt",
        "could not be verified completely",
        "file system check exit code is 8",
        "file system verify or repair failed",
        "filesystem verify or repair failed",
        "-69845",
    ].contains(where: text.contains)
    if damaged {
        return HealthReport(
            identity: v.identity,
            kind: .needsRepair,
            title: L("maintenance.outcome.damaged.title", "Verification found structural errors"),
            detail: L("maintenance.outcome.damaged.detail", "macOS detected filesystem corruption. Full details were saved in the verification log."),
            recommendation: L("maintenance.outcome.damaged.rec", "Back up readable files to another drive first. Then you may run filesystem repair.")
        )
    }
    if text.contains("ownership") {
        return HealthReport(
            identity: v.identity,
            kind: .blocked,
            title: L("maintenance.outcome.blocked.title", "Verification or repair did not run"),
            detail: explain(result),
            recommendation: L("maintenance.outcome.ownership.rec", "If macOS requires ownership or administrator rights, use Disk Utility.")
        )
    }
    return HealthReport(
        identity: v.identity,
        kind: .uncertain,
        title: L("maintenance.outcome.uncertain.title", "Successful completion not confirmed"),
        detail: String(result.text.suffix(3000)),
        recommendation: L("maintenance.outcome.uncertain.rec", "Review the log. Back up your data and open Disk Utility for further diagnostics.")
    )
}

func maintainVolume(
    _ v: Volume,
    repair: Bool,
    approval: HealthReport? = nil,
    acknowledged: Bool = false,
    cancellation: EjectCancellation? = nil,
    environment env: MaintenanceEnvironment = .init(),
    progress: (String) -> Void
) -> HealthReport {
    // Only read-only verification can be cancelled; repair must always run to completion.
    let activeCancellation: EjectCancellation? = repair ? nil : cancellation

    func cancelledReport(logPath: String? = nil) -> HealthReport {
        HealthReport(
            identity: v.identity,
            kind: .overview,
            title: L("maintenance.outcome.cancelled.title", "Verification stopped"),
            detail: L("maintenance.outcome.cancelled.detail", "File system verification was stopped before completion. Your drive was not modified."),
            recommendation: L("maintenance.outcome.cancelled.rec", "You can run file system verification again anytime."),
            logPath: logPath,
            cancelled: true
        )
    }

    func runStep(_ args: [String], log: URL, cancel: EjectCancellation?) -> CommandResult {
        if let cancellable = env.cancellableCommand {
            return cancellable(args, log, cancel, progress)
        }
        return env.command(args, log, progress)
    }

    func blocked(_ text: String) -> HealthReport {
        HealthReport(
            identity: v.identity,
            kind: .blocked,
            title: L("maintenance.blocked.title", "Operation not started"),
            detail: text,
            recommendation: L("maintenance.blocked.rec", "Refresh the list and select the drive again.")
        )
    }

    func attachment() -> Volume? {
        guard let live = env.validate(v), live.identity == v.identity, live.whole == v.whole else { return nil }
        return live
    }
    if v.hasLegacyExport { return diskPilotConflictReport(v) }
    guard let validated = attachment() else {
        return blocked(L("maintenance.blocked.ineligible", "Drive changed, is locked, or does not support this check."))
    }
    if validated.hasLegacyExport { return diskPilotConflictReport(validated) }
    let current: Volume
    if validated.fs.isEmpty && !validated.unpartitionedPlaceholder {
        let details = env.volumeInfo(validated)
        guard let refreshed = attachment() else {
            return blocked(L("maintenance.blocked.ineligible", "Drive changed, is locked, or does not support this check."))
        }
        if refreshed.hasLegacyExport { return diskPilotConflictReport(refreshed) }
        current = enrichFilesystemType(refreshed, volumeInfo: details)
    } else {
        current = validated
    }
    guard repairSupported(current) else {
        return blocked(L("maintenance.blocked.ineligible", "Drive changed, is locked, or does not support this check."))
    }
    if repair {
        guard acknowledged, let approval, approval.identity == v.identity, approval.repairAllowed else {
            return blocked(L("maintenance.blocked.approval", "Repair requires a fresh verification result and explicit acknowledgement of data loss risk."))
        }
    }
    let hardware = env.info(current)
    // diskutil info can take seconds. Never use a previous diagnosis or
    // approval if another driver acquired this attachment while waiting.
    guard let checked = attachment() else {
        return blocked(L("maintenance.blocked.changed_or_log", "Drive changed or log file could not be created."))
    }
    if checked.hasLegacyExport { return diskPilotConflictReport(checked) }
    guard !checked.internalDisk, !checked.locked,
          (checked.fs.isEmpty && validated.fs.isEmpty) || checked.fs.lowercased() == current.fs.lowercased() else {
        return blocked(L("maintenance.blocked.ineligible", "Drive changed, is locked, or does not support this check."))
    }
    guard let info = hardware else {
        return blocked(L("maintenance.blocked.no_info", "Could not inspect hardware status."))
    }
    if hardwareFailing(info) {
        return overview(current, info: info)
    }
    if repair && info["WritableMedia"] as? Bool != true {
        return blocked(L("maintenance.blocked.read_only", "Media is write-protected or writable status was not confirmed. Repair was not started."))
    }
    if activeCancellation?.cancelled == true {
        return cancelledReport()
    }
    guard let log = env.makeLog(repair ? "repair" : "verify") else {
        return blocked(L("maintenance.blocked.changed_or_log", "Drive changed or log file could not be created."))
    }

    progress(
        repair
            ? L("maintenance.progress.repairing", "macOS is repairing the filesystem. Do not disconnect the drive; wait for completion.")
            : L("maintenance.progress.verifying", "macOS is verifying the filesystem. File access may pause briefly.")
    )
    let result = runStep([repair ? "repairVolume" : "verifyVolume", current.id], log: log, cancel: activeCancellation)
    if !repair && activeCancellation?.cancelled == true {
        return cancelledReport(logPath: log.path)
    }
    let after = attachment()
    var report = maintenanceOutcome(after ?? v, result: result)
    report.logPath = log.path
    if (info["WritableMedia"] as? Bool) == false {
        report.mediaReadOnly = true
    }

    guard result.code == 0, !result.timedOut, report.kind == .verified else {
        return report
    }
    guard after != nil else {
        report.kind = .uncertain
        report.title = L("maintenance.changed_after.title", "Drive changed after operation")
        report.recommendation = L("maintenance.changed_after.rec", "Safe state is not confirmed. Refresh the disk list.")
        return report
    }

    if repair {
        guard let verificationLog = env.makeLog("after-repair") else {
            report.kind = .uncertain
            report.title = L("maintenance.after_repair_log.title", "Could not create post-repair verification log")
            return report
        }
        progress(L("maintenance.progress.reverify", "Repair finished. Running an independent re-verification…"))
        let verification = runStep(["verifyVolume", current.id], log: verificationLog, cancel: nil)
        let final = attachment()
        report = maintenanceOutcome(final ?? v, result: verification, repaired: true)
        report.logPath = verificationLog.path
        report.repairLogPath = log.path
        if final == nil {
            report.kind = .uncertain
            report.title = L("maintenance.after_repair_changed.title", "Device changed; result not confirmed")
        }
    }
    return report
}
