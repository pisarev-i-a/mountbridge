// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

let cleanJunkBeforeEjectKey = "cleanJunkBeforeEject"

var cleanJunkBeforeEjectEnabled: Bool {
    get { UserDefaults.standard.bool(forKey: cleanJunkBeforeEjectKey) }
    set { UserDefaults.standard.set(newValue, forKey: cleanJunkBeforeEjectKey) }
}

enum BlockerProtection {
    static let userDefaultsKey = "protectedBlockerBundleIDs"
    static let defaultBundleIDs: Set<String> = ["com.apple.finder"]

    static func configuredBundleIDs(defaults: UserDefaults = .standard) -> Set<String> {
        let custom = defaults.stringArray(forKey: userDefaultsKey) ?? []
        let cleaned = custom
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return defaultBundleIDs.union(cleaned)
    }

    static func setCustomBundleIDs(_ ids: [String], defaults: UserDefaults = .standard) {
        let cleaned = Array(
            Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        ).sorted()
        defaults.set(cleaned, forKey: userDefaultsKey)
    }
}

func shouldProtectBlocker(bundleID: String?, protectedBundleIDs: Set<String>) -> Bool {
    guard let bundleID, !bundleID.isEmpty else { return false }
    return protectedBundleIDs.contains(bundleID)
}

/// Validates that `mountPath` strictly addresses a mounted volume under `/Volumes/<name>`
/// without path traversal or targeting `/Volumes` itself.
func isSafeVolumeMountPath(_ mountPath: String) -> Bool {
    guard mountPath.hasPrefix("/Volumes/"), mountPath.count > "/Volumes/".count else {
        return false
    }
    let suffix = mountPath.dropFirst("/Volumes/".count)
    let components = suffix.split(separator: "/", omittingEmptySubsequences: false)
    guard !components.isEmpty else { return false }
    for comp in components {
        if comp.isEmpty || comp == "." || comp == ".." {
            return false
        }
    }
    return true
}

/// Removes an entry (file, symlink, or directory tree) strictly within `expectedDev`
/// without ever following symlinks.
private func removeTreeNoFollow(
    at path: String,
    expectedDev: dev_t,
    depth: Int,
    shouldStop: () -> Bool
) -> Bool {
    guard depth <= 64, !shouldStop() else { return false }
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    guard st.st_dev == expectedDev else { return false }

    let fileType = st.st_mode & S_IFMT
    if fileType == S_IFLNK || fileType == S_IFREG {
        return Darwin.unlink(path) == 0
    }
    guard fileType == S_IFDIR else { return false }

    guard let dir = opendir(path) else { return false }
    var children: [String] = []
    while let entry = readdir(dir) {
        if shouldStop() {
            closedir(dir)
            return false
        }
        let name = withUnsafePointer(to: entry.pointee.d_name) { ptr -> String in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                String(cString: $0)
            }
        }
        if name == "." || name == ".." { continue }
        children.append(name)
    }
    closedir(dir)

    for child in children {
        if shouldStop() { return false }
        _ = removeTreeNoFollow(
            at: path + "/" + child,
            expectedDev: expectedDev,
            depth: depth + 1,
            shouldStop: shouldStop
        )
    }
    if shouldStop() { return false }
    return rmdir(path) == 0
}

private let rootMacJunkDirectories: Set<String> = [
    ".Spotlight-V100",
    ".Trashes",
    ".fseventsd",
]

private func isMacJunkFileName(_ name: String) -> Bool {
    name == ".DS_Store" || (name.hasPrefix("._") && name.count > 2)
}

/// Only clean writable non-macOS-native volumes (skip Read-Only media and macOS APFS/HFS+
/// volumes so we never fight Time Machine / mds / fseventsd or crawl locked SD cards).
func shouldCleanMacJunkFilesystem(kind: String, writable: Bool) -> Bool {
    guard writable else { return false }
    let lower = kind.lowercased()
    return lower != "apfs" && lower != "hfs"
}

/// Recursively cleans macOS metadata junk inside `rootPath` using `lstat` + `st_dev`
/// boundaries and never follows symbolic links. Honors cancellation and a hard time budget.
func cleanMacJunkUnderDirectory(
    at rootPath: String,
    cancellation: EjectCancellation? = nil,
    timeBudget: Double = 15.0,
    now: () -> Double = { ProcessInfo.processInfo.systemUptime },
    progress: (String) -> Void = { _ in }
) -> Int {
    let deadline = timeBudget.isFinite ? (now() + max(0, timeBudget)) : .infinity
    func shouldStop() -> Bool {
        cancellation?.cancelled == true || now() >= deadline
    }

    guard !shouldStop() else { return 0 }
    var rootStat = stat()
    guard lstat(rootPath, &rootStat) == 0,
          (rootStat.st_mode & S_IFMT) == S_IFDIR else {
        return 0
    }
    let rootDev = rootStat.st_dev
    var removed = 0
    progress(L("eject.progress.cleaning_metadata", "Removing macOS metadata files…"))

    func walk(_ dirPath: String, depth: Int) {
        guard depth <= 64, !shouldStop() else { return }
        guard let dir = opendir(dirPath) else { return }
        var names: [String] = []
        while let entry = readdir(dir) {
            if shouldStop() {
                closedir(dir)
                return
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        closedir(dir)

        for name in names {
            if shouldStop() { return }
            let fullPath = dirPath + "/" + name
            var st = stat()
            guard lstat(fullPath, &st) == 0 else { continue }
            guard st.st_dev == rootDev else { continue }

            let kind = st.st_mode & S_IFMT
            // Never traverse or touch symbolic links so an attacker symlink named `.DS_Store`
            // or `.Trashes` can never be followed or used to trick traversal.
            if kind == S_IFLNK {
                continue
            }

            if depth == 0 && rootMacJunkDirectories.contains(name) {
                if removeTreeNoFollow(at: fullPath, expectedDev: rootDev, depth: depth + 1, shouldStop: shouldStop) {
                    removed += 1
                }
                continue
            }

            if kind == S_IFREG && isMacJunkFileName(name) {
                if Darwin.unlink(fullPath) == 0 {
                    removed += 1
                }
                continue
            }

            if kind == S_IFDIR {
                walk(fullPath, depth: depth + 1)
            }
        }
    }

    walk(rootPath, depth: 0)
    return removed
}

/// Opt-in cleanup of macOS metadata junk (`.DS_Store`, `._*`, `.Spotlight-V100`,
/// `.Trashes`, `.fseventsd`) strictly inside `/Volumes/<volume>`, skipping Read-Only and
/// macOS-native `apfs`/`hfs` mounts, honoring cancellation and time budgets without following symlinks.
func cleanVolumeMacJunk(
    at mountPath: String,
    cancellation: EjectCancellation? = nil,
    timeBudget: Double = 15.0,
    now: () -> Double = { ProcessInfo.processInfo.systemUptime },
    inspectMount: ((String) -> (kind: String, writable: Bool)?)? = nil,
    progress: (String) -> Void = { _ in }
) -> Int {
    guard isSafeVolumeMountPath(mountPath) else { return 0 }
    guard cancellation?.cancelled != true else { return 0 }
    let mountMeta: (kind: String, writable: Bool)
    if let inspectMount {
        guard let info = inspectMount(mountPath) else { return 0 }
        mountMeta = info
    } else {
        // Read the kernel mount table with MNT_NOWAIT: never call blocking statfs()
        // on a stalled local NFS mountpoint before unmounting.
        guard let record = mountedFilesystems().first(where: { $0.path == mountPath }) else { return 0 }
        if record.kind.lowercased() == "nfs" && nfsNotResponding(record) != false {
            return 0
        }
        mountMeta = (kind: record.kind, writable: record.writable)
    }
    guard shouldCleanMacJunkFilesystem(kind: mountMeta.kind, writable: mountMeta.writable) else {
        return 0
    }
    return cleanMacJunkUnderDirectory(
        at: mountPath,
        cancellation: cancellation,
        timeBudget: timeBudget,
        now: now,
        progress: progress
    )
}

/// Cancellation wakes the retry delay; it never interrupts a filesystem request.
final class EjectCancellation {
    private let condition = NSCondition()
    private var value = false
    private var wakeGeneration: UInt64 = 0

    var cancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return value
    }

    func cancel() {
        condition.lock()
        value = true
        condition.broadcast()
        condition.unlock()
    }

    /// Wakes threads sleeping in `wait(_:)` without marking the token cancelled
    /// (so disk disappearance wakes busy retries to detect `.absent` -> `.changed`).
    func wake() {
        condition.lock()
        wakeGeneration &+= 1
        condition.broadcast()
        condition.unlock()
    }

    func wait(_ seconds: Double) {
        condition.lock()
        defer { condition.unlock() }
        let startGen = wakeGeneration
        let end = Date(timeIntervalSinceNow: seconds)
        while !value && wakeGeneration == startGen && Date() < end {
            _ = condition.wait(until: end)
        }
    }
}

enum EjectOutcome: String { case ejected, cancelled, busy, changed, failed, uncertain }

struct EjectResult {
    let outcome: EjectOutcome
    let message: String
    var ok: Bool { outcome == .ejected }
}

struct EjectProgress {
    let attempt: Int
    let message: String
}

enum EjectSnapshot {
    case present(fingerprint: String, mounts: [String])
    case absent
    case unavailable
}

func busyResult(_ result: CommandResult) -> Bool {
    let text = result.text.lowercased()
    // diskutil's whole-disk eject often omits the underlying dissenter.
    // Do not retry hardware, authorization or filesystem failures as busy.
    let fatal = ["i/o error", "input/output", "permission denied", "not permitted", "not authorized", "corrupt"]
    guard result.code != 0,
          !result.timedOut,
          !fatal.contains(where: text.contains) else {
        return false
    }
    if result.busy {
        return true
    }
    return [
        "busy",
        "dissented",
        "in use",
        "at least one volume could not be unmounted",
        "could not be unmounted",
        "couldn't unmount",
        "unable to unmount",
        "-69888",
        "-69673",
    ].contains(where: text.contains)
}

// Parse only process names and IDs, never file names or process arguments.
func blockingProcesses(_ output: String) -> [String] {
    var pid: Int?
    var result = Set<String>()
    for line in output.split(separator: "\n") {
        if line.first == "p" {
            pid = Int(line.dropFirst())
        }
        if line.first == "c", let pid, pid > 0 {
            let name = String(line.dropFirst().prefix(100)).filter { !$0.isNewline && !$0.isASCIIControl }
            if !name.isEmpty {
                result.insert("\(name) (PID \(pid))")
            }
        }
    }
    return result.sorted()
}

private extension Character {
    var isASCIIControl: Bool {
        unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}

/// Only used off the main thread for an explicitly identified DiskPilot export.
/// Neither the path nor a PID from lsof is passed to another command.
func legacyWorkingDirectoryBlockers(_ volume: Volume) -> [String] {
    legacyWorkingDirectoryBlockers(volume, mounts: mountedFilesystems, listing: listWorkingDirectories)
}

func legacyWorkingDirectoryBlockers(
    _ volume: Volume,
    mounts: () -> [MountedFilesystem],
    listing: () -> String?
) -> [String] {
    guard volume.hasLegacyExport, volume.ntfs, let token = ntfsMountToken(volume) else { return [] }
    let path = "/Volumes/DiskPilot-" + token
    func export() -> MountedFilesystem? {
        let matches = mounts().filter { $0.path == path }
        guard matches.count == 1, let record = matches.first, localNTFSRecord(record, path: path) else { return nil }
        return record
    }
    guard let before = export(), let output = listing(), let after = export(),
          before.source == after.source, before.fsid0 == after.fsid0, before.fsid1 == after.fsid1 else { return [] }

    // -d cwd already limits all records to working directories. Some lsof
    // versions additionally emit an f field even without an explicit -Ff.
    var pid: Int32?
    var name: String?
    var cwd = false
    var names = [Int32: String]()
    for line in output.split(separator: "\n") {
        let value = line.dropFirst()
        switch line.first {
        case "p":
            pid = Int32(value)
            name = nil
            cwd = true
        case "c":
            // Never disclose a path, argument list or control sequence as a name.
            name = !value.isEmpty && value.utf8.count <= 100 && !value.contains("/") && !value.contains("\\")
                && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                ? String(value) : nil
        case "f":
            cwd = value == "cwd"
        case "n":
            guard cwd, let pid, pid > 0, let name,
                  value == path || value.hasPrefix(path + "/"),
                  !value.split(separator: "/").contains("..") else { continue }
            names[pid] = name
        default:
            break
        }
    }
    return names.map { "\($0.value) (\($0.key))" }.sorted().prefix(8).map { $0 }
}

/// runData uses a temporary file. CWD paths must stay in memory instead.
/// Poll and drain the pipe while the child runs so a full pipe cannot deadlock.
private func listWorkingDirectories() -> String? {
    let child = Process()
    let pipe = Pipe()
    let done = DispatchSemaphore(value: 0)
    child.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof", isDirectory: false)
    child.arguments = ["-b", "-nP", "-a", "-d", "cwd", "-Fpcn"]
    child.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
    child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
    child.standardInput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    child.standardOutput = pipe
    child.terminationHandler = { _ in done.signal() }
    let deadline = DispatchTime.now() + .seconds(2)
    do { try child.run() } catch { return nil }
    try? pipe.fileHandleForWriting.close()
    defer {
        try? pipe.fileHandleForReading.close()
        if child.isRunning { child.terminate() } // only our own short-lived lsof
    }
    var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
        let now = DispatchTime.now()
        guard now < deadline else { return nil }
        let ms = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
        let ready = poll(&descriptor, 1, max(1, ms))
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0, descriptor.revents & Int16(POLLIN | POLLHUP) != 0 else { return nil }
        let n = buffer.withUnsafeMutableBytes { Darwin.read(descriptor.fd, $0.baseAddress, $0.count) }
        if n < 0 && errno == EINTR { continue }
        guard n >= 0, bytes.count + n <= 2_097_152 else { return nil }
        if n == 0 { break }
        bytes.append(contentsOf: buffer.prefix(n))
    }
    guard done.wait(timeout: deadline) == .success, child.terminationStatus == 0 else { return nil }
    return String(decoding: bytes, as: UTF8.self)
}

func blockerSummary(_ mounts: [String], _ failure: CommandResult) -> String {
    var processes = Set<String>()
    let validMounts = Array(Set(mounts.filter { $0.hasPrefix("/Volumes/") }).sorted().prefix(8))
    if !validMounts.isEmpty {
        let result = run("/usr/sbin/lsof", ["-nP", "-Fpc", "+f", "--"] + validMounts, timeout: 5)
        if !result.timedOut {
            processes.formUnion(blockingProcesses(result.text))
        }
    }
    if !processes.isEmpty {
        return L("eject.blockers.using", "In use by: %@.", processes.sorted().prefix(8).joined(separator: ", "))
    }
    // Disk Arbitration can identify a dissenter even when lsof lacks access.
    let pattern = #"dissented by PID ([0-9]+) \(([^\r\n)]+)\)"#
    if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
       let match = regex.firstMatch(in: failure.text, range: NSRange(failure.text.startIndex..., in: failure.text)),
       let p = Range(match.range(at: 1), in: failure.text),
       let n = Range(match.range(at: 2), in: failure.text) {
        let procName = URL(fileURLWithPath: String(failure.text[n])).lastPathComponent
        return L("eject.blockers.holding", "Held by %@ (PID %@).", procName, String(failure.text[p]))
    }
    return L("eject.blockers.generic", "macOS reports the drive is busy. Process list may be unavailable.")
}

/// Injectable boundaries allow destructive scenarios to be exercised without user media.
struct EjectEnvironment {
    var snapshot: () -> EjectSnapshot
    var command: (_ timeout: Double) -> CommandResult
    var blockers: ([String], CommandResult) -> String
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var wait: (Double) -> Void
    var releaseBlockers: (([String]) -> String)? = nil
    var preEjectCleanup: (([String]) -> Void)? = nil
    var preEjectCleanupWithProgress: (([String], (String) -> Void) -> Void)? = nil
}

// Negative codes are internal. Keep an uncertain helper close distinct from
// a diskutil timeout, so the user sees the actual localized write-back warning.
private let unconfirmedNTFSDrain: Int32 = -3

struct EjectEngine {
    var maxWait: Double = 600
    var retryInterval: Double = 3

    func perform(
        environment env: EjectEnvironment,
        cancellation: EjectCancellation,
        progress: (EjectProgress) -> Void
    ) -> EjectResult {
        var deadline = env.now() + maxWait
        var fingerprint: String?
        var attempt = 0
        var ranPreEjectCleanup = false

        while true {
            if cancellation.cancelled {
                return EjectResult(
                    outcome: .cancelled,
                    message: L("eject.cancelled", "Ejection wait canceled. Eject the drive again before unplugging the cable.")
                )
            }
            if env.now() >= deadline {
                return EjectResult(
                    outcome: .busy,
                    message: L("eject.timeout_10m", "Could not eject the drive within 10 minutes. Close open files and try again. Do not unplug the cable yet.")
                )
            }

            let current = env.snapshot()
            guard case let .present(identity, mounts) = current else {
                if case .absent = current {
                    return EjectResult(
                        outcome: .changed,
                        message: L("eject.absent", "Drive disappeared before ejection was confirmed. Safe removal was not confirmed.")
                    )
                }
                return EjectResult(
                    outcome: .uncertain,
                    message: L("eject.unavailable", "Could not verify drive status. Ejection stopped; do not unplug the cable yet.")
                )
            }

            if let fingerprint, fingerprint != identity {
                return EjectResult(
                    outcome: .changed,
                    message: L("eject.changed", "Drive identity or partition layout changed. Ejection stopped; select the drive again.")
                )
            }
            fingerprint = identity

            // Snapshot may take time. Recheck cancellation and budget before mutation.
            if cancellation.cancelled { continue }
            if !ranPreEjectCleanup, !mounts.isEmpty,
               (env.preEjectCleanupWithProgress != nil || env.preEjectCleanup != nil) {
                ranPreEjectCleanup = true
                if let cleanupWithProgress = env.preEjectCleanupWithProgress {
                    cleanupWithProgress(mounts) { message in
                        progress(EjectProgress(attempt: 0, message: message))
                    }
                } else if let cleanup = env.preEjectCleanup {
                    cleanup(mounts)
                }
                if cancellation.cancelled { continue }
                // Start the 10-minute eject retry deadline AFTER pre-eject cleanup finishes.
                deadline = env.now() + maxWait
            }

            let remaining = deadline - env.now()
            if remaining <= 0 { continue }

            attempt += 1
            progress(EjectProgress(
                attempt: attempt,
                message: L("eject.progress.attempt", "Safely ejecting all partitions · attempt %d…", attempt)
            ))
            let result = env.command(min(40, remaining))

            if result.code == unconfirmedNTFSDrain {
                return EjectResult(outcome: .uncertain, message: result.text)
            }
            // A timeout is ambiguous even if the device subsequently disappears.
            if result.timedOut {
                return EjectResult(outcome: .uncertain, message: explain(result))
            }

            if result.code == 0 {
                progress(EjectProgress(
                    attempt: attempt,
                    message: L("eject.progress.verifying", "Verifying safe disconnection…")
                ))
                // Short bounded settling window. Never issue another eject after success.
                var unmountedChecks = 0
                var sawUnavailable = false
                for index in 0..<5 {
                    switch env.snapshot() {
                    case .absent:
                        return EjectResult(
                            outcome: .ejected,
                            message: L("eject.ok.absent", "Drive ejected. It is now safe to unplug the cable.")
                        )
                    case .unavailable:
                        sawUnavailable = true
                        unmountedChecks = 0
                    case let .present(current, mounts):
                        sawUnavailable = false
                        if current != fingerprint {
                            return EjectResult(
                                outcome: .changed,
                                message: L("eject.changed.after", "A different device appeared after ejection. Check the disk list.")
                            )
                        }
                        unmountedChecks = mounts.isEmpty ? unmountedChecks + 1 : 0
                        if unmountedChecks >= 2 {
                            return EjectResult(
                                outcome: .ejected,
                                message: L("eject.ok.unmounted", "macOS confirmed ejection and all volumes are unmounted. It is now safe to unplug the cable.")
                            )
                        }
                    }
                    if index < 4 { env.wait(0.25) }
                }
                if sawUnavailable {
                    return EjectResult(
                        outcome: .uncertain,
                        message: L("eject.uncertain.verify", "macOS accepted the request, but disconnection could not be verified. Do not unplug the cable yet.")
                    )
                }
                return EjectResult(
                    outcome: .uncertain,
                    message: L("eject.uncertain.still_present", "macOS accepted the request, but the drive is still visible. Safe removal is not confirmed; do not unplug the cable yet.")
                )
            }

            guard busyResult(result) else {
                return EjectResult(outcome: .failed, message: explain(result))
            }
            if cancellation.cancelled { continue }

            let detail = env.blockers(mounts, result)
            // Revalidate after diagnostics before asking applications to quit.
            var released = ""
            if !cancellation.cancelled,
               let release = env.releaseBlockers,
               case let .present(checked, currentMounts) = env.snapshot(),
               checked == identity {
                released = release(currentMounts)
            }
            progress(EjectProgress(
                attempt: attempt,
                message: L(
                    "eject.progress.retry",
                    "%@ %@ Retrying automatically for up to 10 minutes. If an app prompts to save files, respond in its window.",
                    detail,
                    released
                )
            ))
            env.wait(min(retryInterval, max(0, deadline - env.now())))
        }
    }
}

func physicalFingerprint(_ description: [String: Any]) -> String {
    ["DeviceIdentifier", "MediaSession", "DeviceTreePath", "DiskUUID", "MediaName", "TotalSize"]
        .map { String(describing: description[$0] ?? "") }
        .joined(separator: "|")
}

func ejectSnapshot(
    _ volume: Volume,
    requireSelection: Bool = true,
    readInventory: () -> Inventory = { Inventory.read(timeout: 15) },
    readMounts: () -> [MountedFilesystem] = mountedFilesystems,
    describe: (String, [MountedFilesystem]) -> [String: Any]? = { diskDescription($0, mounted: $1) }
) -> EjectSnapshot {
    let inventory = readInventory()
    guard inventory.error == nil, validWholeDisk(volume.whole) else { return .unavailable }
    let mounted = readMounts()
    guard !mounted.isEmpty else { return .unavailable }
    guard inventory.wholes.contains(volume.whole) else {
        // Exclusion (e.g. startup protection) is not proof of disappearance.
        return describe(volume.whole, mounted) == nil ? .absent : .unavailable
    }
    guard let disk = describe(volume.whole, mounted),
          disk["DeviceIdentifier"] as? String == volume.whole,
          disk["Internal"] as? Bool == false,
          disk["VirtualOrPhysical"] as? String == "Physical",
          let session = disk["MediaSession"] as? String, (UInt64(session) ?? 0) > 0 else { return .unavailable }
    let siblings = inventory.volumes.filter { $0.whole == volume.whole }
    // Pin only the attachment the user selected, including when a queued
    // operation starts after a hotplug. Once pinned, partial teardown is OK.
    if requireSelection {
        guard (UInt64(volume.mediaSession) ?? 0) > 0, !volume.internalDisk,
              siblings.contains(where: { $0.identity == volume.identity && !$0.internalDisk }),
              let selected = describe(volume.id, mounted),
              Volume(selected, whole: volume.whole).identity == volume.identity else { return .unavailable }
    }
    // Refuse before optional cleanup, blocker handling or an eject attempt.
    guard !siblings.contains(where: \.hasLegacyExport) else { return .unavailable }
    // Use physical whole-disk fingerprint so vanishing sibling partitions during teardown never look like disk replacement.
    let fingerprint = physicalFingerprint(disk)
    let directMounts = mounted.filter { record in
        if let bsd = bsdDeviceFromMountSource(record.source) {
            if bsd == volume.whole
                || bsd.hasPrefix(volume.whole + "s")
                || siblings.contains(where: { $0.id == bsd }) {
                return true
            }
        }
        return record.source == "/dev/" + volume.whole
            || record.source.hasPrefix("/dev/" + volume.whole + "s")
            || siblings.contains(where: { "/dev/" + $0.id == record.source })
    }.map(\.path)
    return .present(
        fingerprint: fingerprint,
        mounts: Array(Set(siblings.filter(\.mounted).map(\.mount) + directMounts + (inventory.mountsByWhole[volume.whole] ?? [])))
    )
}

func isDriverDrainingReply(_ reply: Reply) -> Bool {
    guard !reply.ok && reply.uncertain == true else { return false }
    if reply.code == ReplyCode.driverDraining { return true }
    return reply.message.contains("Драйвер NTFS ещё завершает работу")
        || reply.message.contains("still finishing write-back")
}

/// Polls helper unmount cleanly when mbcache is still draining large dirty buffers on USB HDDs.
func unmountLocalNTFSWithDrain(
    _ sibling: Volume,
    cancellation: EjectCancellation? = nil,
    maxWait: Double = 60,
    call: (Request, Int) -> Reply = helperCall,
    hasReceipt: (String) -> Bool = { localNTFSReceipt($0) != nil },
    guardHeld: (String) -> Bool = ntfsGuardHeld
) -> Reply {
    let boundedMaxWait = max(1.0, maxWait)
    let deadline = ProcessInfo.processInfo.systemUptime + boundedMaxWait
    var request = Request(action: "unmount", device: sibling.id, identity: sibling.identity)
    request.unmountTimeout = max(2, Int(ceil(boundedMaxWait)))
    let initialCallTimeout = min(70, max(5, Int(ceil(boundedMaxWait)) + 2))
    var reply = call(request, initialCallTimeout)
    while isDriverDrainingReply(reply) {
        if cancellation?.cancelled == true {
            return Reply(ok: false, message: L("eject.ntfs.cancelled", "Ejection canceled."), code: ReplyCode.cancelled)
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { break }
        let sleepInterval = min(1.5, remaining)
        if let cancellation {
            cancellation.wait(sleepInterval)
        } else {
            Thread.sleep(forTimeInterval: sleepInterval)
        }
        if cancellation?.cancelled == true {
            return Reply(ok: false, message: L("eject.ntfs.cancelled", "Ejection canceled."), code: ReplyCode.cancelled)
        }
        if !hasReceipt(sibling.id) {
            // A clean guard removes the receipt just before releasing the device.
            // Do not report completion while it still owns the raw device.
            if guardHeld(sibling.id) { continue }
            return Reply(ok: true, message: L("ntfs.unmount.ok", "Local NTFS volume unmounted."), code: ReplyCode.ok)
        }
        let retryRemaining = deadline - ProcessInfo.processInfo.systemUptime
        if retryRemaining <= 0 { break }
        request.unmountTimeout = max(2, Int(ceil(retryRemaining)))
        let retryCallTimeout = min(70, max(5, Int(ceil(retryRemaining)) + 2))
        reply = call(request, retryCallTimeout)
    }
    return reply
}

private func ntfsGuardHeld(_ id: String) -> Bool {
    validDevice(id) && isDeviceLockHeld(at: "/var/run/local.mountbridge/dev-\(id).lock")
}

/// Re-read the attachment after a possibly long NTFS write-back. A whole-disk
/// command must not target a reused BSD number or bypass a new NTFS writer.
/// The sleep path has no whole-disk fingerprint, so require the complete set
/// of IOMedia identities, including currently unmounted siblings.
func reverifiedUnmountTarget(
    _ siblings: [Volume],
    readInventory: () -> Inventory = { Inventory.read(timeout: 3) },
    receiptFor: (String) -> NTFSLocalMount? = localNTFSReceipt,
    guardHeld: (String) -> Bool = ntfsGuardHeld
) -> Bool {
    guard let whole = siblings.first?.whole, validWholeDisk(whole),
          siblings.allSatisfy({ $0.whole == whole && !$0.internalDisk && !$0.hasLegacyExport
              && (UInt64($0.mediaSession) ?? 0) > 0 }) else { return false }
    let fresh = readInventory()
    guard fresh.error == nil, fresh.wholes.contains(whole) else { return false }
    let current = fresh.volumes.filter { $0.whole == whole }
    return current.count == siblings.count &&
        Set(current.map(\.identity)) == Set(siblings.map(\.identity)) &&
        current.allSatisfy { v in
            !v.internalDisk && !v.hasLegacyExport && !guardHeld(v.id)
                && receiptFor(v.id)?.identity != v.identity
        }
}

/// Executes one eject attempt: re-verifies the physical disk (using whole-disk fingerprint when
/// provided so partial APFS container teardown never breaks retries), drains any MountBridge-managed
/// local NTFS siblings using a dedicated drain budget, and then issues `diskutil eject` with
/// a fresh timeout so a slow USB HDD write-back drain never starves the final eject call.
func executeEjectCommand(
    _ volume: Volume,
    timeout: Double,
    cancellation: EjectCancellation,
    expectedPhysicalFingerprint: String? = nil,
    readInventory: () -> Inventory = { Inventory.read(timeout: 15) },
    describeWhole: (String) -> [String: Any]? = { diskDescription($0) },
    receiptFor: (String) -> NTFSLocalMount? = localNTFSReceipt,
    guardHeld: (String) -> Bool = ntfsGuardHeld,
    drainLocalNTFS: (Volume, EjectCancellation, Double) -> Reply = { sibling, cancel, maxWait in
        unmountLocalNTFSWithDrain(sibling, cancellation: cancel, maxWait: maxWait)
    },
    runEject: (String, Double) -> CommandResult = { whole, ejectTimeout in
        run("/usr/sbin/diskutil", ["eject", whole], timeout: ejectTimeout)
    }
) -> CommandResult {
    let inventory = readInventory()
    guard inventory.error == nil, inventory.wholes.contains(volume.whole) else {
        return CommandResult(code: 1, text: L("eject.reverify_failed", "Could not re-verify the device."))
    }
    if inventory.volumes.contains(where: { $0.whole == volume.whole && $0.hasLegacyExport }) {
        return CommandResult(code: 1, text: diskPilotConflictMessage)
    }
    if let expectedPhysicalFingerprint {
        guard let disk = describeWhole(volume.whole),
              physicalFingerprint(disk) == expectedPhysicalFingerprint else {
            return CommandResult(code: 1, text: L("eject.reverify_failed", "Could not re-verify the device."))
        }
    } else {
        guard inventory.volumes.contains(where: { $0.identity == volume.identity }) else {
            return CommandResult(code: 1, text: L("eject.reverify_failed", "Could not re-verify the device."))
        }
    }

    let drainBudget = min(120.0, max(70.0, timeout))
    let siblings = inventory.volumes.filter { $0.whole == volume.whole }
    var drained = false
    for sibling in siblings {
        if let receipt = receiptFor(sibling.id), receipt.identity == sibling.identity {
            if cancellation.cancelled {
                return CommandResult(code: 1, text: L("eject.ntfs.cancelled", "Ejection canceled."))
            }
            let reply = drainLocalNTFS(sibling, cancellation, drainBudget)
            if !reply.ok {
                let isBusy = reply.retryable == true || reply.code == ReplyCode.busy
                return CommandResult(
                    code: reply.uncertain == true ? unconfirmedNTFSDrain : 1,
                    text: reply.message,
                    busy: isBusy
                )
            }
            drained = true
        } else if guardHeld(sibling.id) {
            return CommandResult(code: 1, text: L("ntfs.unmount.draining", "The NTFS driver is still finishing write-back. Do not unplug the drive yet."), busy: true)
        }
    }

    if drained {
        guard !cancellation.cancelled,
              reverifiedUnmountTarget(siblings, readInventory: readInventory, receiptFor: receiptFor, guardHeld: guardHeld) else {
            return CommandResult(code: 1, text: L("eject.reverify_failed", "Could not re-verify the device."))
        }
        if let expectedPhysicalFingerprint {
            guard let disk = describeWhole(volume.whole),
                  physicalFingerprint(disk) == expectedPhysicalFingerprint else {
                return CommandResult(code: 1, text: L("eject.reverify_failed", "Could not re-verify the device."))
            }
        }
    }

    guard timeout > 0, !cancellation.cancelled else {
        return CommandResult(code: 1, text: L("eject.stopped", "Ejection wait stopped; do not unplug the cable yet."))
    }
    let ejectTimeout = min(40.0, timeout)
    return runEject(volume.whole, ejectTimeout)
}

func ejectEnvironment(
    _ volume: Volume,
    cancellation: EjectCancellation,
    cleanJunkBeforeEject: Bool = false
) -> EjectEnvironment {
    var lockedFingerprint: String? = nil
    return EjectEnvironment(
        snapshot: {
            let snap = ejectSnapshot(volume, requireSelection: lockedFingerprint == nil)
            if lockedFingerprint == nil, case let .present(fp, _) = snap {
                lockedFingerprint = fp
            }
            return snap
        },
        command: { timeout in
            executeEjectCommand(
                volume,
                timeout: timeout,
                cancellation: cancellation,
                expectedPhysicalFingerprint: lockedFingerprint
            )
        },
        blockers: blockerSummary,
        wait: { cancellation.wait($0) },
        preEjectCleanupWithProgress: cleanJunkBeforeEject ? { mounts, reportProgress in
            for mountPath in mounts {
                if cancellation.cancelled { break }
                _ = cleanVolumeMacJunk(
                    at: mountPath,
                    cancellation: cancellation,
                    timeBudget: 15.0,
                    progress: reportProgress
                )
            }
        } : nil
    )
}
