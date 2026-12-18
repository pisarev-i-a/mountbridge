// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

enum DiskFormatKind: String, CaseIterable, Codable, Identifiable {
    case ntfs, exfat, apfs, jhfsPlus, fat32

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ntfs: return "NTFS"
        case .exfat: return "exFAT"
        case .apfs: return "APFS"
        case .jhfsPlus: return "Mac OS Extended (HFS+)"
        case .fat32: return "FAT32 (MS-DOS)"
        }
    }

    var subtitle: String {
        switch self {
        case .ntfs:
            return L("format.kind.ntfs.subtitle", "Windows + Mac (via MountBridge) · any file size · best for Windows drives")
        case .exfat:
            return L("format.kind.exfat.subtitle", "Windows + Mac natively without drivers · any file size")
        case .apfs:
            return L("format.kind.apfs.subtitle", "Mac only (SSD & flash drives) · fastest performance and snapshots")
        case .jhfsPlus:
            return L("format.kind.jhfs.subtitle", "Compatible with older Macs and Time Machine")
        case .fat32:
            return L("format.kind.fat32.subtitle", "Legacy TVs, consoles, and car stereos · max 4 GB file size")
        }
    }

    var diskutilName: String {
        switch self {
        case .ntfs: return "ExFAT"
        case .exfat: return "ExFAT"
        case .apfs: return "APFS"
        case .jhfsPlus: return "JHFS+"
        case .fat32: return "FAT32"
        }
    }

    var requiresAdmin: Bool { self == .ntfs }

    var labelHint: String {
        switch self {
        case .ntfs:
            return L("format.hint.ntfs", "Up to 32 characters, excluding \\ / : * ? \" < > | and a leading -")
        case .exfat:
            return L("format.hint.exfat", "Up to 11 characters (exFAT limit), excluding \\ / : * ? \" < > | and a leading -")
        case .fat32:
            return L("format.hint.fat32", "Up to 11 ASCII characters (A–Z, 0–9, space, - _), no leading -")
        case .apfs, .jhfsPlus:
            return L("format.hint.apple", "Up to 255 UTF-8 bytes, excluding : / and a leading -")
        }
    }
}

enum PartitionScheme: String, CaseIterable, Codable, Identifiable {
    case gpt, mbr

    var id: String { rawValue }
    var diskutilArg: String { self == .gpt ? "GPT" : "MBRFormat" }

    var title: String {
        self == .gpt
            ? L("format.scheme.gpt.title", "GPT (Recommended)")
            : L("format.scheme.mbr.title", "MBR (Legacy TVs / up to 2 TB)")
    }

    var subtitle: String {
        self == .gpt
            ? L("format.scheme.gpt.subtitle", "Standard for Mac, Windows, and MountBridge · unique partition UUID and drives of any size")
            : L("format.scheme.mbr.subtitle", "Only for older TVs/media players and drives up to 2 TB")
    }
}

let maxMBRDiskBytes: Int64 = 2_199_023_255_552

func allowedSchemes(for format: DiskFormatKind, diskSize: Int64) -> [PartitionScheme] {
    if format == .apfs { return [.gpt] }
    if diskSize > 0 && diskSize <= maxMBRDiskBytes { return [.gpt, .mbr] }
    return [.gpt]
}

struct LabelValidation: Equatable {
    var ok: Bool
    var sanitized: String
    var error: String?
}

func validateDiskLabel(_ raw: String, format: DiskFormatKind) -> LabelValidation {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return LabelValidation(ok: false, sanitized: "", error: L("format.label.empty", "Enter a volume name."))
    }
    if trimmed.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
        return LabelValidation(ok: false, sanitized: "", error: L("format.label.control_chars", "Volume name cannot contain control characters."))
    }
    if trimmed.hasPrefix("-") {
        return LabelValidation(ok: false, sanitized: "", error: L("format.label.no_leading_dash", "Volume name cannot start with a hyphen “-”."))
    }
    if trimmed == "." || trimmed == ".." {
        return LabelValidation(ok: false, sanitized: "", error: L("format.error.invalid_label", "Invalid volume name."))
    }

    let windowsForbidden = CharacterSet(charactersIn: "\\/:*?\"<>|")
    switch format {
    case .ntfs:
        if trimmed.utf16.count > 32 {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.ntfs_too_long", "NTFS volume name cannot exceed 32 characters."))
        }
        if trimmed.rangeOfCharacter(from: windowsForbidden) != nil {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.ntfs_forbidden", "NTFS volume name cannot contain \\ / : * ? \" < > |"))
        }
        return LabelValidation(ok: true, sanitized: trimmed, error: nil)

    case .exfat:
        if trimmed.utf16.count > 11 {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.exfat_too_long", "exFAT volume name cannot exceed 11 characters."))
        }
        if trimmed.rangeOfCharacter(from: windowsForbidden) != nil {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.exfat_forbidden", "exFAT volume name cannot contain \\ / : * ? \" < > |"))
        }
        return LabelValidation(ok: true, sanitized: trimmed, error: nil)

    case .fat32:
        let upper = trimmed.uppercased()
        if upper.count > 11 {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.fat32_too_long", "FAT32 volume name cannot exceed 11 characters."))
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_- ")
        if !upper.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.fat32_forbidden", "FAT32 allows only ASCII letters A–Z, digits, space, - and _."))
        }
        return LabelValidation(ok: true, sanitized: upper, error: nil)

    case .apfs, .jhfsPlus:
        if trimmed.utf8.count > 255 {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.apple_too_long", "Volume name is too long (maximum 255 UTF-8 bytes)."))
        }
        if trimmed.contains("/") || trimmed.contains(":") {
            return LabelValidation(ok: false, sanitized: "", error: L("format.label.apple_forbidden", "Volume name cannot contain / or :."))
        }
        return LabelValidation(ok: true, sanitized: trimmed, error: nil)
    }
}

struct FormatTarget: Equatable, Identifiable {
    var whole: String
    var mediaName: String
    var totalSize: Int64
    var mediaSession: String
    var writableMedia: Bool
    var internalDisk: Bool
    var isPhysical: Bool
    var isStartup: Bool
    var siblings: [Volume]
    var id: String { whole }
    var displayName: String { mediaName.isEmpty ? whole : mediaName }
}

func validFormatTarget(_ target: FormatTarget) -> String? {
    guard validWholeDisk(target.whole) else {
        return L("format.target.invalid_id", "Invalid physical disk identifier.")
    }
    if target.siblings.contains(where: \.hasLegacyExport) { return diskPilotConflictMessage }
    if target.internalDisk {
        return L("format.target.internal", "Internal drives are protected from formatting.")
    }
    if !target.isPhysical {
        return L("format.target.not_physical", "Formatting is only available for external physical drives.")
    }
    if target.isStartup {
        return L("format.target.startup", "The startup disk is protected from formatting.")
    }
    if !target.writableMedia {
        return L("format.target.read_only", "Media is write-protected.")
    }
    if target.totalSize <= 0 {
        return L("format.target.invalid_size", "Could not confirm the physical disk size.")
    }
    if target.siblings.contains(where: { $0.internalDisk || $0.mount == "/" || $0.mount.hasPrefix("/System/") }) {
        return L("format.target.system_partition", "A system volume was detected on this drive; formatting is prohibited.")
    }
    return nil
}

func resolveFormatTarget(whole: String) -> FormatTarget? {
    guard validWholeDisk(whole) else { return nil }
    let inv = Inventory.read(timeout: 15)
    guard inv.error == nil, inv.wholes.contains(whole), let desc = diskDescription(whole) else {
        return nil
    }
    // Fail closed if full disk topology cannot be verified for startup-disk protection.
    guard let allTrees = plist(["list", "-plist"], timeout: 15)?["AllDisksAndPartitions"] as? [[String: Any]] else {
        return nil
    }
    let protected = startupPhysicalDevices(allTrees)
    let siblings = inv.volumes.filter { $0.whole == whole }
    return FormatTarget(
        whole: whole,
        mediaName: desc["MediaName"] as? String ?? "",
        totalSize: (desc["TotalSize"] as? NSNumber)?.int64Value ?? 0,
        mediaSession: desc["MediaSession"] as? String ?? "",
        writableMedia: desc["WritableMedia"] as? Bool ?? false,
        internalDisk: desc["Internal"] as? Bool ?? true,
        isPhysical: (desc["VirtualOrPhysical"] as? String) == "Physical",
        isStartup: protected.contains(whole),
        siblings: siblings
    )
}

struct FormatPlan: Equatable {
    var target: FormatTarget
    var format: DiskFormatKind
    var scheme: PartitionScheme
    var label: String
    var requiresAdmin: Bool { format.requiresAdmin }
}

struct FormatResult: Equatable {
    var ok: Bool
    var message: String
    var logPath: String? = nil
    var formattedVolumeID: String? = nil
    var preflightPassed: Bool = false
    var cancelled: Bool = false
    var permissionRequired: Bool = false
    var permissionTargetService: Bool = false
}

func formatPermissionDenied(_ result: CommandResult) -> Bool {
    let lower = result.text.lowercased()
    return result.code != 0 && !result.timedOut &&
        (result.text.contains("MOUNTBRIDGE_FORMAT_HELPER_FDA_REQUIRED")
            || result.text.contains("MOUNTBRIDGE_FORMAT_FDA_REQUIRED")
            || lower.contains("operation not permitted"))
}

func formatPermissionTargetsHelper(_ result: CommandResult) -> Bool {
    result.text.contains("MOUNTBRIDGE_FORMAT_HELPER_FDA_REQUIRED")
}

func parseFormatAuthToken(_ text: String) -> String? {
    for line in text.components(separatedBy: .newlines).reversed() {
        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("MOUNTBRIDGE_FORMAT_AUTH ") else { continue }
        for token in s.split(separator: " ") where token.hasPrefix("token=") {
            let value = String(token.dropFirst(6))
            if isValidFormatAuthToken(value) { return value }
        }
    }
    return nil
}

func parseFormattedPartition(_ text: String) -> String? {
    for line in text.components(separatedBy: .newlines).reversed() {
        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("MOUNTBRIDGE_FORMAT_OK ") else { continue }
        for token in s.split(separator: " ") where token.hasPrefix("part=") {
            let part = String(token.dropFirst(5))
            if validDevice(part) { return part }
        }
    }
    return nil
}

func formatCancelledByUser(_ result: CommandResult) -> Bool {
    let lower = result.text.lowercased()
    return result.code != 0 && !result.timedOut &&
        (lower.contains("user canceled") || lower.contains("(-128)") || lower.contains("отменено пользователем"))
}

func bundledFormatPaths() -> (script: String, mkntfs: String, preflight: String)? {
    let fm = FileManager.default
    guard let scriptURL = Bundle.main.url(forResource: "format-disk", withExtension: "sh"),
          fm.isExecutableFile(atPath: scriptURL.path) else {
        return nil
    }
    let bundleBin = Bundle.main.resourceURL?.appendingPathComponent("NTFSPayload/bin")
    let mkntfsCandidates = [
        helperDirectory + "/bin/mkntfs",
        bundleBin?.appendingPathComponent("mkntfs").path,
    ].compactMap { $0 }
    let preflightCandidates = [
        helperDirectory + "/bin/ntfs-preflight",
        bundleBin?.appendingPathComponent("ntfs-preflight").path,
    ].compactMap { $0 }
    guard let mkntfs = mkntfsCandidates.first(where: { fm.isExecutableFile(atPath: $0) }),
          let preflight = preflightCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
        return nil
    }
    return (scriptURL.path, mkntfs, preflight)
}

func runHelperNTFSFormat(
    _ plan: FormatPlan,
    log: URL,
    authToken: String? = nil,
    call: (Request, Int) -> Reply = helperCall,
    progress: (String) -> Void
) -> (attempted: Bool, needsAdminAuth: Bool, result: CommandResult) {
    progress(L("format.progress.ntfs_helper", "Formatting %@ as NTFS (\"%@\") via MountBridge helper…", plan.target.whole, plan.label))
    let request = Request(
        action: "format",
        device: plan.target.whole,
        identity: plan.target.mediaSession,
        formatLabel: plan.label,
        formatScheme: plan.scheme.diskutilArg,
        formatSize: plan.target.totalSize,
        formatMediaName: plan.target.mediaName,
        formatSession: plan.target.mediaSession,
        formatAuthToken: authToken
    )
    let reply = call(request, 300)
    // When the current helper is running but requires admin authorization (ad-hoc build),
    // authorize a single-use root ticket and re-run inside MountBridge NTFS.app so formatting
    // reuses the helper's existing Full Disk Access without invoking raw disk opens via osascript.
    if authToken == nil &&
       (reply.notStarted == true || reply.code == ReplyCode.notStarted) &&
       reply.protocolVersion == ntfsProtocolVersion {
        return (false, true, CommandResult(code: 1, text: reply.message))
    }
    // Fall back to standalone osascript ONLY when the helper service is not running or predates protocol v10.
    if reply.notStarted == true || reply.code == ReplyCode.notStarted {
        return (false, false, CommandResult(code: 1, text: reply.message))
    }
    if let version = reply.protocolVersion, version < ntfsProtocolVersion {
        return (false, false, CommandResult(code: 1, text: reply.message))
    }

    let text: String
    if reply.permissionRequired == true &&
       !reply.message.contains("MOUNTBRIDGE_FORMAT_HELPER_FDA_REQUIRED") &&
       !reply.message.contains("MOUNTBRIDGE_FORMAT_FDA_REQUIRED") {
        text = "MOUNTBRIDGE_FORMAT_HELPER_FDA_REQUIRED: " + reply.message
    } else {
        text = reply.message
    }
    _ = writeAtomically(data: Data((text + "\n").utf8), to: log.path, mode: 0o600)
    return (true, false, CommandResult(code: reply.ok ? 0 : 1, text: text, timedOut: reply.uncertain == true))
}

func buildOsascriptFormatAuthArguments(
    _ plan: FormatPlan,
    script: String,
    uid: uid_t = getuid()
) -> [String] {
    let appleScript = """
    on run argv
      set cmd to "/bin/bash " & quoted form of (item 1 of argv)
      repeat with i from 2 to (count of argv)
        set cmd to cmd & " " & quoted form of (item i of argv)
      end repeat
      set cmd to cmd & " 2>&1"
      do shell script cmd with administrator privileges without altering line endings
    end run
    """
    return [
        "-e", appleScript,
        "--",
        script,
        "--authorize-helper",
        String(uid),
        plan.target.whole,
        plan.label,
        plan.scheme.diskutilArg,
        String(plan.target.totalSize),
        plan.target.mediaName,
        plan.target.mediaSession,
    ]
}

func authorizeHelperNTFSFormat(
    _ plan: FormatPlan,
    script: String,
    log: URL,
    progress: (String) -> Void
) -> (token: String?, result: CommandResult) {
    progress(L("format.progress.ntfs_admin", "Requesting administrator permission and formatting %@ as NTFS (\"%@\")…", plan.target.whole, plan.label))
    let args = buildOsascriptFormatAuthArguments(plan, script: script)
    let result = maintenanceCommand("/usr/bin/osascript", args, log: log, progress: progress)
    guard result.code == 0, !result.timedOut, let token = parseFormatAuthToken(result.text) else {
        return (nil, result)
    }
    return (token, result)
}

func buildOsascriptFormatArguments(
    _ plan: FormatPlan,
    paths: (script: String, mkntfs: String, preflight: String)
) -> [String] {
    let appleScript = """
    on run argv
      set cmd to "/bin/bash " & quoted form of (item 1 of argv)
      repeat with i from 2 to (count of argv)
        set cmd to cmd & " " & quoted form of (item i of argv)
      end repeat
      set cmd to cmd & " 2>&1"
      do shell script cmd with administrator privileges without altering line endings
    end run
    """
    return [
        "-e", appleScript,
        "--",
        paths.script,
        plan.target.whole,
        plan.label,
        plan.scheme.diskutilArg,
        String(plan.target.totalSize),
        plan.target.mediaName,
        paths.mkntfs,
        paths.preflight,
        plan.target.mediaSession,
    ]
}

func runPrivilegedNTFSFormatScript(
    _ plan: FormatPlan,
    paths: (script: String, mkntfs: String, preflight: String),
    log: URL,
    progress: (String) -> Void
) -> CommandResult {
    progress(L("format.progress.ntfs_admin", "Requesting administrator permission and formatting %@ as NTFS (\"%@\")…", plan.target.whole, plan.label))
    let args = buildOsascriptFormatArguments(plan, paths: paths)
    return maintenanceCommand("/usr/bin/osascript", args, log: log, progress: progress)
}

struct FormatEnvironment {
    var validateTarget: (String) -> FormatTarget? = resolveFormatTarget
    var unmountLocalNTFS: (Volume) -> Reply = { unmountLocalNTFSWithDrain($0) }
    var hasLocalNTFSReceipt: (Volume) -> Bool = { volume in
        guard let receipt = localNTFSReceipt(volume.id) else { return false }
        return receipt.identity == volume.identity
    }
    var runNativeErase: (FormatPlan, URL, (String) -> Void) -> CommandResult = { plan, log, progress in
        maintenanceCommand(
            "/usr/sbin/diskutil",
            ["eraseDisk", plan.format.diskutilName, plan.label, plan.scheme.diskutilArg, "/dev/" + plan.target.whole],
            log: log,
            progress: progress
        )
    }
    var runPrivilegedNTFSFormat: (FormatPlan, URL, (String) -> Void) -> CommandResult = { plan, log, progress in
        // Prefer root MountBridgeHelper so NTFS formatting always reuses the single
        // Full Disk Access grant on MountBridge NTFS.app (even on ad-hoc builds via a
        // single-use admin-authorized ticket, avoiding osascript raw-disk TCC issues).
        let helperAttempt = runHelperNTFSFormat(plan, log: log, progress: progress)
        if helperAttempt.attempted {
            return helperAttempt.result
        }
        guard let paths = bundledFormatPaths() else {
            return CommandResult(
                code: 1,
                text: L("format.error.missing_tools", "Bundled NTFS formatting tools (format-disk.sh, mkntfs, ntfs-preflight) were not found. Please reinstall MountBridge.")
            )
        }
        if helperAttempt.needsAdminAuth {
            let auth = authorizeHelperNTFSFormat(plan, script: paths.script, log: log, progress: progress)
            guard let token = auth.token else {
                return auth.result
            }
            let authorized = runHelperNTFSFormat(plan, log: log, authToken: token, progress: progress)
            if authorized.attempted {
                return authorized.result
            }
        }
        return runPrivilegedNTFSFormatScript(plan, paths: paths, log: log, progress: progress)
    }
    var makeLog: (String) -> URL? = maintenanceLog
}

func performDiskFormat(
    _ plan: FormatPlan,
    confirmedDiskID: String,
    acknowledged: Bool,
    environment env: FormatEnvironment = .init(),
    progress: (String) -> Void
) -> FormatResult {
    func rejected(_ text: String) -> FormatResult {
        FormatResult(ok: false, message: text)
    }

    guard acknowledged else {
        return rejected(L("format.error.ack_required", "Confirmation to erase all data on the drive is required."))
    }
    guard confirmedDiskID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == plan.target.whole.lowercased() else {
        return rejected(L("format.error.confirm_id", "Enter the exact disk identifier (%@) to confirm.", plan.target.whole))
    }

    let labelCheck = validateDiskLabel(plan.label, format: plan.format)
    guard labelCheck.ok else {
        return rejected(labelCheck.error ?? L("format.error.invalid_label", "Invalid volume name."))
    }
    if let reason = validFormatTarget(plan.target) {
        return rejected(reason)
    }
    guard allowedSchemes(for: plan.format, diskSize: plan.target.totalSize).contains(plan.scheme) else {
        return rejected(L("format.error.scheme_unsupported", "Partition scheme %@ is not supported for the selected format or disk size.", plan.scheme.title))
    }
    guard let current = env.validateTarget(plan.target.whole) else {
        return rejected(L("format.error.disk_missing", "Disk %@ is no longer present. Operation stopped.", plan.target.whole))
    }
    if let reason = validFormatTarget(current) {
        return rejected(reason)
    }
    guard current.mediaSession == plan.target.mediaSession,
          current.totalSize == plan.target.totalSize,
          current.mediaName == plan.target.mediaName else {
        return rejected(L("format.error.disk_changed", "The drive changed after opening the format sheet. Close the sheet and select the drive again."))
    }

    // Cleanly unmount any MountBridge-managed NTFS mounts on this physical disk first.
    for sibling in current.siblings where env.hasLocalNTFSReceipt(sibling) {
        progress(L("format.progress.unmounting", "Safely unmounting \"%@\" via MountBridge helper…", sibling.name))
        let reply = env.unmountLocalNTFS(sibling)
        if !reply.ok {
            return rejected(L("format.error.unmount_failed", "Could not safely unmount \"%@\" before formatting: %@", sibling.name, reply.message))
        }
    }

    // Re-validate immediately before destructive step.
    guard let verified = env.validateTarget(plan.target.whole),
          validFormatTarget(verified) == nil,
          verified.mediaSession == plan.target.mediaSession,
          verified.totalSize == plan.target.totalSize,
          verified.mediaName == plan.target.mediaName else {
        return rejected(L("format.error.changed_before_erase", "The device changed immediately before formatting. Operation safely aborted."))
    }

    guard let log = env.makeLog("format") else {
        return rejected(L("format.error.create_log", "Could not create the formatting log."))
    }

    let normalizedPlan = FormatPlan(target: verified, format: plan.format, scheme: plan.scheme, label: labelCheck.sanitized)
    let result: CommandResult
    if normalizedPlan.format == .ntfs {
        progress(L("format.progress.ntfs_helper", "Formatting %@ as NTFS (\"%@\") via MountBridge helper…", verified.whole, normalizedPlan.label))
        result = env.runPrivilegedNTFSFormat(normalizedPlan, log, progress)
    } else {
        progress(L("format.progress.native", "Formatting %@ as %@ (\"%@\")…", verified.whole, normalizedPlan.format.title, normalizedPlan.label))
        result = env.runNativeErase(normalizedPlan, log, progress)
    }

    if formatCancelledByUser(result) {
        return FormatResult(
            ok: false,
            message: L("format.result.cancelled", "Formatting canceled by user. The drive was not modified."),
            logPath: log.path,
            cancelled: true
        )
    }
    if formatPermissionDenied(result) {
        let targetsService = formatPermissionTargetsHelper(result)
        let message = targetsService
            ? L(
                "format.result.fda_required_service",
                "macOS denied MountBridge NTFS helper access to the drive for formatting. Open System Settings → Privacy & Security → Full Disk Access, click “+”, select MountBridge NTFS.app (use Shift+Cmd+G or Copy Path), enable it, and try again."
            )
            : L(
                "format.result.fda_required",
                "macOS denied direct device access for NTFS formatting. Set up the MountBridge NTFS service and enable Full Disk Access for MountBridge NTFS (or MountBridge) in System Settings → Privacy & Security → Full Disk Access, then try again."
            )
        return FormatResult(
            ok: false,
            message: message,
            logPath: log.path,
            permissionRequired: true,
            permissionTargetService: targetsService
        )
    }
    if result.code != 0 || result.timedOut {
        return FormatResult(
            ok: false,
            message: L("format.result.failed", "Formatting failed: %@", explain(result)),
            logPath: log.path
        )
    }
    if normalizedPlan.format == .ntfs {
        guard let part = parseFormattedPartition(result.text) else {
            return FormatResult(
                ok: false,
                message: L("format.result.unconfirmed_part", "NTFS formatting finished without confirming the new partition. Check the log and disk list."),
                logPath: log.path
            )
        }
        return FormatResult(
            ok: true,
            message: L(
                "format.result.ntfs_ok",
                "Drive “%@” (%@) formatted as NTFS (%@) and passed safety verification.",
                normalizedPlan.label,
                part,
                normalizedPlan.scheme.title
            ),
            logPath: log.path,
            formattedVolumeID: part,
            preflightPassed: true
        )
    }
    return FormatResult(
        ok: true,
        message: L(
            "format.result.native_ok",
            "Drive \"%@\" (%@) formatted as %@ (%@).",
            normalizedPlan.label,
            verified.whole,
            normalizedPlan.format.title,
            normalizedPlan.scheme.title
        ),
        logPath: log.path
    )
}
