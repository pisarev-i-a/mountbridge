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

let immutableProtectedProcessNames: Set<String> = [
    "kernel_task", "launchd", "windowserver", "loginwindow", "finder",
    "diskarbitrationd", "diskmanagementd", "storagekitd",
    "mountbridge", "mountbridgehelper", "mb-guard", "mb-nfs",
    "ntfs-preflight", "ntfs-replay", "ntfs-undo", "ntfs-3g-nfs", "ntfs-3g-nfs.bin", "go-nfsv4",
    "mds", "mds_stores", "mdworker", "mdworker_shared", "fseventsd",
    "coreaudiod", "bluetoothd", "configd", "opendirectoryd", "notifyd", "syslogd",
    "usereventagent", "dock", "systemuiserver", "controlcenter", "spotlight",
]

let immutableProtectedBundleIDs: Set<String> = [
    "com.apple.finder",
    "com.apple.loginwindow",
    "com.apple.dock",
    "com.apple.systemuiserver",
    "com.apple.controlcenter",
    "com.apple.spotlight",
    "io.github.mountbridge.app",
    "local.mountbridge.app",
    "io.github.mountbridge.ntfs.helper",
    "local.mountbridge.ntfs.helper",
]

let spotlightSystemDaemonNames: Set<String> = [
    "mds", "mds_stores", "mdworker", "mdworker_shared", "fseventsd",
]

let statelessPreviewHelperNames: Set<String> = [
    "quicklookuiservice",
    "qlmanage",
    "quicklookthumbnailing",
    "thumbnailextension",
    "quicklooksatellite",
    "thumbnailsagent",
    "com.apple.quicklook.thumbnailsagent",
]

func isImmutableProtectedBlocker(
    pid: Int32,
    name: String,
    bundleID: String? = nil,
    executablePath: String? = nil
) -> Bool {
    if pid <= 1 || pid == getpid() || pid == getppid() {
        return true
    }
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if immutableProtectedProcessNames.contains(cleanName) {
        return true
    }
    if let executablePath, !executablePath.isEmpty {
        let base = URL(fileURLWithPath: executablePath).lastPathComponent.lowercased()
        if immutableProtectedProcessNames.contains(base) {
            return true
        }
    }
    if let bundleID, !bundleID.isEmpty {
        let lower = bundleID.lowercased()
        if immutableProtectedBundleIDs.contains(lower)
            || lower == AppIdentity.bundleIdentifier.lowercased()
            || lower == (Bundle.main.bundleIdentifier ?? "").lowercased() {
            return true
        }
    }
    return false
}

func isSpotlightSystemDaemonName(_ name: String) -> Bool {
    spotlightSystemDaemonNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
}

func isStatelessPreviewHelperName(_ name: String, executablePath: String? = nil) -> Bool {
    let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if statelessPreviewHelperNames.contains(lower) {
        return true
    }
    if let executablePath, !executablePath.isEmpty {
        let base = URL(fileURLWithPath: executablePath).lastPathComponent.lowercased()
        if statelessPreviewHelperNames.contains(base) {
            return true
        }
    }
    return false
}

func processExecutablePath(pid: Int32) -> String? {
    guard pid > 0 else { return nil }
    var path = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
    return String(cString: path)
}

func shouldProtectBlocker(bundleID: String?, protectedBundleIDs: Set<String>) -> Bool {
    guard let bundleID, !bundleID.isEmpty else { return false }
    if immutableProtectedBundleIDs.contains(bundleID.lowercased()) {
        return true
    }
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
    private var consumedWakeGeneration: UInt64 = 0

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
        let end = Date(timeIntervalSinceNow: seconds)
        while !value && wakeGeneration == consumedWakeGeneration && Date() < end {
            _ = condition.wait(until: end)
        }
        // Keep a wake that arrived just before the engine entered its retry wait.
        consumedWakeGeneration = wakeGeneration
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
    var blockers: [BlockingProcess] = []
    var mounts: [String] = []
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

private func sanitizeBlockerProcessName(_ raw: Substring) -> String {
    let trimmed = String(raw.prefix(100))
        .filter { !$0.isNewline && !$0.isASCIIControl }
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("\\") else { return "" }
    return trimmed
}

private func blockerSortRank(_ category: BlockerCategory) -> Int {
    switch category {
    case .regularApp: return 0
    case .background: return 1
    case .systemHelper: return 2
    case .protected: return 3
    case .systemDaemon: return 4
    }
}

/// Parses `lsof -b -w -nP -Fpcufa` output into structured `BlockingProcess` records
/// without ever requesting or disclosing personal file paths.
func parseDetailedBlockers(
    _ output: String,
    mounts: [String],
    pidInfo: (Int32) -> (uid: UInt32, startSec: UInt64, startUsec: UInt64)? = processIdentityInfo,
    pidPath: (Int32) -> String? = processExecutablePath,
    selfPID: Int32 = getpid(),
    parentPID: Int32 = getppid()
) -> [BlockingProcess] {
    struct Accumulator {
        var name: String = ""
        var uid: UInt32? = nil
        var isWriting: Bool = false
        var hasCWD: Bool = false
        var hasNonCWDFD: Bool = false
        var hasTxtFD: Bool = false
    }

    var map: [Int32: Accumulator] = [:]
    var currentPID: Int32? = nil
    var currentFD: String = ""

    for line in output.split(separator: "\n") {
        guard let prefix = line.first else { continue }
        let value = line.dropFirst()
        switch prefix {
        case "p":
            if let parsed = Int32(value), parsed > 1, parsed != selfPID, parsed != parentPID {
                currentPID = parsed
                currentFD = ""
                if map[parsed] == nil {
                    map[parsed] = Accumulator()
                }
            } else {
                currentPID = nil
                currentFD = ""
            }
        case "c":
            if let pid = currentPID {
                let clean = sanitizeBlockerProcessName(value)
                if !clean.isEmpty {
                    map[pid]?.name = clean
                }
            }
        case "u":
            if let pid = currentPID, let parsedUID = UInt32(value) {
                map[pid]?.uid = parsedUID
            }
        case "f":
            currentFD = String(value)
            if let pid = currentPID {
                if currentFD == "cwd" {
                    map[pid]?.hasCWD = true
                } else if currentFD == "txt" {
                    map[pid]?.hasTxtFD = true
                    map[pid]?.hasNonCWDFD = true
                } else if !currentFD.isEmpty {
                    map[pid]?.hasNonCWDFD = true
                }
            }
        case "a":
            if let pid = currentPID, currentFD != "cwd", currentFD != "txt" {
                let mode = value.trimmingCharacters(in: .whitespaces)
                if mode == "w" || mode == "u" {
                    map[pid]?.isWriting = true
                }
            }
        default:
            break
        }
    }

    let validMounts = mounts.filter(isSafeVolumeMountPath)
    var results: [BlockingProcess] = []
    for (pid, acc) in map {
        let execPath = pidPath(pid)
        let fallbackName = execPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        let resolvedName = acc.name.isEmpty ? sanitizeBlockerProcessName(Substring(fallbackName)) : acc.name
        guard !resolvedName.isEmpty else { continue }

        let info = pidInfo(pid)
        let uid = info?.uid ?? acc.uid ?? 0
        let startSec = info?.startSec ?? 0
        let startUsec = info?.startUsec ?? 0
        let onDisk = acc.hasTxtFD || (execPath.map { path in
            validMounts.contains { path.hasPrefix($0 + "/") }
        } ?? false)

        let category: BlockerCategory
        if isSpotlightSystemDaemonName(resolvedName) || uid == 0 {
            category = .systemDaemon
        } else if isImmutableProtectedBlocker(pid: pid, name: resolvedName, executablePath: execPath) {
            category = .protected
        } else if !acc.isWriting && isStatelessPreviewHelperName(resolvedName, executablePath: execPath) {
            category = .systemHelper
        } else {
            category = .background
        }

        results.append(BlockingProcess(
            pid: pid,
            startSec: startSec,
            startUsec: startUsec,
            uid: uid,
            name: resolvedName,
            bundleID: nil,
            isWriting: acc.isWriting,
            isCWDOnly: acc.hasCWD && !acc.hasNonCWDFD && !acc.isWriting,
            category: category,
            executableOnDisk: onDisk
        ))
    }

    return sortBlockingProcesses(results)
}

func sortBlockingProcesses(_ list: [BlockingProcess]) -> [BlockingProcess] {
    list.sorted { a, b in
        if a.isWriting != b.isWriting { return a.isWriting && !b.isWriting }
        let ra = blockerSortRank(a.category)
        let rb = blockerSortRank(b.category)
        if ra != rb { return ra < rb }
        let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return a.pid < b.pid
    }
}

func parseDissenterBlocker(
    from failureText: String,
    pidInfo: (Int32) -> (uid: UInt32, startSec: UInt64, startUsec: UInt64)? = processIdentityInfo,
    pidPath: (Int32) -> String? = processExecutablePath
) -> BlockingProcess? {
    let pattern = #"dissented by PID ([0-9]+) \(([^\r\n)]+)\)"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
          let match = regex.firstMatch(in: failureText, range: NSRange(failureText.startIndex..., in: failureText)),
          let p = Range(match.range(at: 1), in: failureText),
          let n = Range(match.range(at: 2), in: failureText),
          let pid = Int32(failureText[p]),
          pid > 1, pid != getpid(), pid != getppid() else {
        return nil
    }
    let rawName = URL(fileURLWithPath: String(failureText[n])).lastPathComponent
    let name = sanitizeBlockerProcessName(Substring(rawName))
    guard !name.isEmpty else { return nil }
    let info = pidInfo(pid)
    let execPath = pidPath(pid)
    let uid = info?.uid ?? 0
    let category: BlockerCategory
    if isSpotlightSystemDaemonName(name) || uid == 0 {
        category = .systemDaemon
    } else if isImmutableProtectedBlocker(pid: pid, name: name, executablePath: execPath) {
        category = .protected
    } else if isStatelessPreviewHelperName(name, executablePath: execPath) {
        category = .systemHelper
    } else {
        category = .background
    }
    return BlockingProcess(
        pid: pid,
        startSec: info?.startSec ?? 0,
        startUsec: info?.startUsec ?? 0,
        uid: uid,
        name: name,
        bundleID: nil,
        isWriting: false,
        isCWDOnly: false,
        category: category,
        executableOnDisk: false
    )
}

/// Scans open files/CWDs on `mounts` using non-blocking `lsof -b -w -nP -Fpcufa`
/// (with a guarded `+f` fallback only when all target mounts are responsive).
func scanBlockingProcesses(
    mounts: [String],
    fallbackFailure: CommandResult? = nil,
    runCommand: (String, [String], Double) -> CommandResult = run
) -> [BlockingProcess] {
    let validMounts = Array(Set(mounts.filter(isSafeVolumeMountPath)).sorted().prefix(8))
    var found: [BlockingProcess] = []
    if !validMounts.isEmpty {
        let nonBlocking = runCommand("/usr/sbin/lsof", ["-b", "-w", "-nP", "-Fpcufa", "--"] + validMounts, 3.0)
        if !nonBlocking.timedOut {
            found = parseDetailedBlockers(nonBlocking.text, mounts: validMounts)
        }
        if found.isEmpty {
            let mounted = mountedFilesystems()
            let anyStalledNFS = validMounts.contains { path in
                guard let record = mounted.first(where: { $0.path == path }) else { return false }
                return record.kind.lowercased() == "nfs" && nfsNotResponding(record) != false
            }
            if !anyStalledNFS {
                let fallbackScan = runCommand("/usr/sbin/lsof", ["-w", "-nP", "-Fpcufa", "+f", "--"] + validMounts, 2.5)
                if !fallbackScan.timedOut {
                    found = parseDetailedBlockers(fallbackScan.text, mounts: validMounts)
                }
            }
        }
    }
    if let failureText = fallbackFailure?.text,
       let dissenter = parseDissenterBlocker(from: failureText),
       !found.contains(where: { $0.pid == dissenter.pid }) {
        found.append(dissenter)
        found = sortBlockingProcesses(found)
    }
    return Array(found.prefix(16))
}

func formatBlockerSummary(_ blockers: [BlockingProcess], fallbackFailure: CommandResult) -> String {
    if !blockers.isEmpty {
        let names = blockers.prefix(8).map { "\($0.name) (PID \($0.pid))" }
        return L("eject.blockers.using", "In use by: %@.", names.joined(separator: ", "))
    }
    // Disk Arbitration can identify a dissenter even when lsof lacks access.
    let pattern = #"dissented by PID ([0-9]+) \(([^\r\n)]+)\)"#
    if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
       let match = regex.firstMatch(in: fallbackFailure.text, range: NSRange(fallbackFailure.text.startIndex..., in: fallbackFailure.text)),
       let p = Range(match.range(at: 1), in: fallbackFailure.text),
       let n = Range(match.range(at: 2), in: fallbackFailure.text) {
        let procName = URL(fileURLWithPath: String(fallbackFailure.text[n])).lastPathComponent
        return L("eject.blockers.holding", "Held by %@ (PID %@).", procName, String(fallbackFailure.text[p]))
    }
    return L("eject.blockers.generic", "macOS reports the drive is busy. Process list may be unavailable.")
}

func blockerSummary(_ mounts: [String], _ failure: CommandResult) -> String {
    let found = scanBlockingProcesses(mounts: mounts, fallbackFailure: failure)
    return formatBlockerSummary(found, fallbackFailure: failure)
}

struct BlockerStopReport: Equatable {
    var stopped: [String] = []
    var forceStopped: [String] = []
    var stillRunning: [String] = []
    var skippedProtected: [String] = []
    var summary: String = ""

    var anySignaled: Bool { !stopped.isEmpty || !forceStopped.isEmpty }
}

/// Injectable POSIX/AppKit hooks so two-phase gentle->force blocker stopping can be
/// exhaustively tested (including PID reuse, UID boundaries, and denylist immunity).
struct BlockerStopHooks {
    var currentUID: () -> UInt32 = { getuid() }
    var selfPID: () -> Int32 = { getpid() }
    var parentPID: () -> Int32 = { getppid() }
    var pidInfo: (Int32) -> (uid: UInt32, startSec: UInt64, startUsec: UInt64)? = processIdentityInfo
    var pidPath: (Int32) -> String? = processExecutablePath
    var bundleIDForPID: (Int32) -> String? = { _ in nil }
    var isRegularApp: (Int32) -> Bool = { _ in false }
    var holdsMount: (Int32, [String]) -> Bool = { pid, mounts in
        let validMounts = Array(Set(mounts.filter(isSafeVolumeMountPath)).sorted().prefix(8))
        guard !validMounts.isEmpty else { return false }
        let nonBlocking = run("/usr/sbin/lsof", ["-b", "-w", "-nP", "-a", "-p", String(pid), "-Fp", "--"] + validMounts, timeout: 3)
        if !nonBlocking.timedOut && blockerPIDsFromFieldOutput(nonBlocking.text).contains(pid) {
            return true
        }
        let mounted = mountedFilesystems()
        let anyStalledNFS = validMounts.contains { path in
            guard let record = mounted.first(where: { $0.path == path }) else { return false }
            return record.kind.lowercased() == "nfs" && nfsNotResponding(record) != false
        }
        guard !anyStalledNFS else { return false }
        let fallback = run("/usr/sbin/lsof", ["-w", "-nP", "-a", "-p", String(pid), "-Fp", "+f", "--"] + validMounts, timeout: 2.5)
        return !fallback.timedOut && blockerPIDsFromFieldOutput(fallback.text).contains(pid)
    }
    var gentleStop: (Int32) -> Bool = { pid in kill(pid, SIGTERM) == 0 }
    var forceStop: (Int32) -> Bool = { pid in kill(pid, SIGKILL) == 0 }
    var waitStep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
}

func blockerPIDsFromFieldOutput(_ output: String) -> Set<pid_t> {
    Set(
        output
            .split(separator: "\n")
            .filter { $0.first == "p" }
            .compactMap { Int32($0.dropFirst()) }
            .filter { $0 > 1 }
    )
}

/// Positive evidence, not the absence of a parsed writer. A missing access mode,
/// unexpected descriptor type (e.g. a mapping), or incomplete result must not
/// authorize a force-stop. cwd and executable text are not writable file handles.
func hasOnlyReadBlockerHandles(_ result: CommandResult, pid: Int32) -> Bool {
    guard !result.timedOut, result.code == 0 else { return false }
    var sawProcess = false
    var sawHandle = false
    var fd: String?
    var mode: String?

    func validHandle() -> Bool {
        guard let fd else { return true }
        if fd == "cwd" || fd == "txt" { return mode == nil || mode == "" || mode == "r" }
        return !fd.isEmpty && fd.utf8.allSatisfy { (48...57).contains($0) } && mode == "r"
    }

    for line in result.text.split(separator: "\n") {
        let field = String(line.dropFirst())
        switch line.first {
        case "p":
            guard !sawProcess, Int32(field) == pid else { return false }
            sawProcess = true
        case "f":
            guard sawProcess, validHandle() else { return false }
            fd = field
            mode = nil
            sawHandle = true
        case "a":
            guard fd != nil, mode == nil else { return false }
            mode = field.trimmingCharacters(in: .whitespaces)
        default:
            return false
        }
    }
    return sawProcess && sawHandle && validHandle()
}

func forceStopVerifiedReaders(
    _ targets: [BlockingProcess],
    protectedBundleIDs: Set<String>,
    canContinue: () -> Bool,
    liveReadOnly: (Int32) -> Bool,
    hooks: BlockerStopHooks = .init()
) -> BlockerStopReport {
    var report = BlockerStopReport()
    let uid = hooks.currentUID()
    guard uid != 0 else { return report }
    let protected = protectedBundleIDs.union(BlockerProtection.defaultBundleIDs)
    var seen = Set<Int32>()
    var messages: [String] = []

    for target in targets.prefix(16) {
        guard canContinue() else { break }
        let pid = target.pid
        guard seen.insert(pid).inserted, pid > 1, pid != hooks.selfPID(), pid != hooks.parentPID(),
              target.uid == uid, target.startSec > 0, target.canGentleStop, !target.isWriting else { continue }
        func verifiedIdentity() -> Bool {
            guard let live = hooks.pidInfo(pid), live.uid == uid, live.startSec == target.startSec,
                  live.startUsec == target.startUsec, let path = hooks.pidPath(pid) else { return false }
            let bundle = hooks.bundleIDForPID(pid) ?? target.bundleID
            return !isImmutableProtectedBlocker(pid: pid, name: target.name, bundleID: bundle, executablePath: path)
                && !shouldProtectBlocker(bundleID: bundle, protectedBundleIDs: protected)
        }
        guard verifiedIdentity(), liveReadOnly(pid), canContinue(), verifiedIdentity(), hooks.forceStop(pid) else { continue }
        report.forceStopped.append("\(target.name) (PID \(pid))")
        messages.append(L("blocker.proc_force_stop", "Force-stopped %@ (PID %d).", target.name, pid))
    }

    report.summary = report.forceStopped.isEmpty
        ? L("blocker.stop.none_eligible", "No stoppable user processes remain on this drive.")
        : messages.joined(separator: " ")
    return report
}

/// Safely stops ONLY user-owned, non-protected client processes verified by
/// `(pid, startSec, startUsec)`, `uid == getuid() != 0`, denylist/protection check,
/// and live handle confirmation on `mounts`.
///
/// Phase A always attempts a graceful quit (`terminate()` / `SIGTERM`) first and polls
/// for clean exit. Phase B (`SIGKILL` / `forceTerminate()`) runs ONLY when `force == true`
/// AND only after re-verifying `(pid, startSec, startUsec)`, UID, protection, and active
/// mount handle on each surviving process. Never unmounts or touches system daemons.
func stopBlockingProcessesCore(
    _ targets: [BlockingProcess],
    mounts: [String],
    force: Bool,
    protectedBundleIDs: Set<String> = BlockerProtection.defaultBundleIDs,
    gentleWaitLimit: Double = 2.5,
    forceWaitLimit: Double = 2.0,
    cancelled: () -> Bool = { false },
    hooks: BlockerStopHooks = .init()
) -> BlockerStopReport {
    var report = BlockerStopReport()
    let validMounts = Array(Set(mounts.filter(isSafeVolumeMountPath)).sorted().prefix(8))
    let callerUID = hooks.currentUID()
    let myPID = hooks.selfPID()
    let myPPID = hooks.parentPID()
    let mergedProtected = protectedBundleIDs.union(BlockerProtection.defaultBundleIDs)

    guard !validMounts.isEmpty, callerUID != 0, !cancelled() else {
        return report
    }

    func stillAliveSameProcess(_ target: BlockingProcess) -> Bool {
        guard let live = hooks.pidInfo(target.pid) else { return false }
        guard live.uid == callerUID && live.uid != 0 else { return false }
        if target.startSec > 0 || target.startUsec > 0 {
            return live.startSec == target.startSec && live.startUsec == target.startUsec
        }
        return true
    }

    func verifyEligible(_ target: BlockingProcess) -> Bool {
        guard target.pid > 1,
              target.pid != myPID,
              target.pid != myPPID,
              target.category != .protected,
              target.category != .systemDaemon else {
            return false
        }
        guard stillAliveSameProcess(target) else { return false }
        let execPath = hooks.pidPath(target.pid)
        let liveBundleID = hooks.bundleIDForPID(target.pid) ?? target.bundleID
        if isImmutableProtectedBlocker(
            pid: target.pid,
            name: target.name,
            bundleID: liveBundleID,
            executablePath: execPath
        ) || shouldProtectBlocker(bundleID: liveBundleID, protectedBundleIDs: mergedProtected) {
            return false
        }
        return hooks.holdsMount(target.pid, validMounts)
    }

    var seenPIDs = Set<Int32>()
    var gentleTargets: [BlockingProcess] = []
    var messages: [String] = []

    for target in targets.prefix(16) {
        if cancelled() { break }
        guard seenPIDs.insert(target.pid).inserted else { continue }
        let execPath = hooks.pidPath(target.pid)
        let liveBundleID = hooks.bundleIDForPID(target.pid) ?? target.bundleID
        if target.category == .protected
            || target.category == .systemDaemon
            || isImmutableProtectedBlocker(pid: target.pid, name: target.name, bundleID: liveBundleID, executablePath: execPath)
            || shouldProtectBlocker(bundleID: liveBundleID, protectedBundleIDs: mergedProtected) {
            report.skippedProtected.append("\(target.name) (PID \(target.pid))")
            continue
        }
        guard verifyEligible(target) else { continue }
        if hooks.gentleStop(target.pid) {
            gentleTargets.append(target)
            let label = "\(target.name) (PID \(target.pid))"
            if hooks.isRegularApp(target.pid) {
                messages.append(L("blocker.app_quit", "Requested quit for %@ (PID %d).", target.name, target.pid))
            } else {
                messages.append(L("blocker.proc_term", "Requested stop for %@ (PID %d).", target.name, target.pid))
            }
            report.stopped.append(label)
        }
    }

    guard !gentleTargets.isEmpty else {
        if messages.isEmpty {
            report.summary = L("blocker.stop.none_eligible", "No stoppable user processes remain on this drive.")
        } else {
            report.summary = messages.joined(separator: " ")
        }
        return report
    }

    // Poll cleanly for Phase A (graceful) exits before escalating or waking EjectEngine.
    let gentleDeadline = hooks.now() + max(0.0, gentleWaitLimit)
    while !cancelled() && hooks.now() < gentleDeadline {
        let anyAlive = gentleTargets.contains(where: stillAliveSameProcess)
        if !anyAlive { break }
        hooks.waitStep(min(0.1, max(0.0, gentleDeadline - hooks.now())))
    }

    var survivors = gentleTargets.filter(stillAliveSameProcess)

    if force && !survivors.isEmpty && !cancelled() {
        var forcedTargets: [BlockingProcess] = []
        for target in survivors {
            if cancelled() { break }
            // Re-verify exact process identity, UID, protection, and active mount handle before SIGKILL!
            guard verifyEligible(target) else { continue }
            if hooks.forceStop(target.pid) {
                forcedTargets.append(target)
                let label = "\(target.name) (PID \(target.pid))"
                report.forceStopped.append(label)
                messages.append(L("blocker.proc_force_stop", "Force-stopped %@ (PID %d).", target.name, target.pid))
            }
        }
        if !forcedTargets.isEmpty {
            let forceDeadline = hooks.now() + max(0.0, forceWaitLimit)
            while !cancelled() && hooks.now() < forceDeadline {
                let anyAlive = forcedTargets.contains(where: stillAliveSameProcess)
                if !anyAlive { break }
                hooks.waitStep(min(0.1, max(0.0, forceDeadline - hooks.now())))
            }
        }
        survivors = gentleTargets.filter(stillAliveSameProcess)
    }

    report.stillRunning = survivors.map { "\($0.name) (PID \($0.pid))" }
    report.summary = messages.joined(separator: " ")
    return report
}

/// Injectable boundaries allow destructive scenarios to be exercised without user media.
struct EjectEnvironment {
    var snapshot: () -> EjectSnapshot
    var command: (_ timeout: Double) -> CommandResult
    var blockers: ([String], CommandResult) -> String
    var inspectBlockers: (([String], CommandResult) -> [BlockingProcess])? = nil
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var wait: (Double) -> Void
    var releaseStatelessHelpers: (([BlockingProcess], [String]) -> Bool)? = nil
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

            let foundBlockers: [BlockingProcess]
            let detail: String
            if let inspect = env.inspectBlockers {
                foundBlockers = inspect(mounts, result)
                detail = formatBlockerSummary(foundBlockers, fallbackFailure: result)
            } else {
                foundBlockers = []
                detail = env.blockers(mounts, result)
            }

            // Tier-1 safe release: stateless preview/thumbnail helpers owned by current user (never writers).
            var releasedStateless = false
            if !cancellation.cancelled,
               !foundBlockers.isEmpty,
               let releaseHelpers = env.releaseStatelessHelpers {
                releasedStateless = releaseHelpers(foundBlockers, mounts)
            }

            // Revalidate after diagnostics before asking applications to quit.
            var released = ""
            if !cancellation.cancelled,
               let release = env.releaseBlockers,
               case let .present(checked, currentMounts) = env.snapshot(),
               checked == identity {
                released = release(currentMounts)
            }
            let remainingBlockers = releasedStateless
                ? foundBlockers.filter { $0.category != .systemHelper }
                : foundBlockers
            progress(EjectProgress(
                attempt: attempt,
                message: L(
                    "eject.progress.retry",
                    "%@ %@ Retrying automatically for up to 10 minutes. If an app prompts to save files, respond in its window.",
                    detail,
                    released
                ),
                blockers: remainingBlockers,
                mounts: mounts
            ))
            let sleepDuration: Double
            if releasedStateless && remainingBlockers.isEmpty {
                sleepDuration = min(0.35, max(0, deadline - env.now()))
            } else if !released.isEmpty {
                sleepDuration = min(0.6, min(retryInterval, max(0, deadline - env.now())))
            } else {
                sleepDuration = min(retryInterval, max(0, deadline - env.now()))
            }
            env.wait(sleepDuration)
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
/// When a cancellation token is provided (interactive eject), helper requests are sliced into
/// short 10-second windows so "Cancel Wait" responds promptly instead of blocking up to 70 seconds.
func unmountLocalNTFSWithDrain(
    _ sibling: Volume,
    cancellation: EjectCancellation? = nil,
    maxWait: Double = 60,
    call: (Request, Int) -> Reply = helperCall,
    hasReceipt: (String) -> Bool = { localNTFSReceipt($0) != nil },
    guardHeld: (String) -> Bool = ntfsGuardHeld,
    progress: ((String) -> Void)? = nil
) -> Reply {
    let boundedMaxWait = max(1.0, maxWait)
    let deadline = ProcessInfo.processInfo.systemUptime + boundedMaxWait
    var request = Request(action: "unmount", device: sibling.id, identity: sibling.identity)
    let sliceLimit: Double = cancellation != nil ? 10.0 : boundedMaxWait
    let initialSlice = min(sliceLimit, boundedMaxWait)
    request.unmountTimeout = max(2, Int(ceil(initialSlice)))
    let initialCallTimeout = min(70, max(5, Int(ceil(initialSlice)) + 2))
    var reply = call(request, initialCallTimeout)
    while isDriverDrainingReply(reply) {
        progress?(reply.message)
        if cancellation?.cancelled == true {
            return Reply(ok: false, message: L("eject.ntfs.cancelled", "Ejection canceled."), code: ReplyCode.cancelled)
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { break }
        let sleepInterval = min(cancellation != nil ? 0.5 : 1.5, remaining)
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
        let retrySlice = min(sliceLimit, retryRemaining)
        request.unmountTimeout = max(2, Int(ceil(retrySlice)))
        let retryCallTimeout = min(70, max(5, Int(ceil(retrySlice)) + 2))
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
    readInventory: () -> Inventory = { Inventory.read(timeout: 6) },
    receiptFor: (String) -> NTFSLocalMount? = localNTFSReceipt,
    guardHeld: (String) -> Bool = ntfsGuardHeld
) -> Bool {
    guard let whole = siblings.first?.whole, validWholeDisk(whole),
          siblings.allSatisfy({ $0.whole == whole && !$0.internalDisk && !$0.hasLegacyExport
              && (UInt64($0.mediaSession) ?? 0) > 0 }) else { return false }
    var fresh = readInventory()
    if fresh.error != nil {
        Thread.sleep(forTimeInterval: 0.3)
        fresh = readInventory()
    }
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
    // Reuse the fresh inventory captured by snapshot() for the immediate pre-command check
    // (valid for <= 0.75s) to avoid running `diskutil list -plist` twice back-to-back per attempt.
    // Post-drain re-verification always performs a fresh Inventory.read().
    var recentSnapshot: (time: Double, inventory: Inventory)? = nil
    return EjectEnvironment(
        snapshot: {
            let inv = Inventory.read(timeout: 15)
            let snap = ejectSnapshot(volume, requireSelection: lockedFingerprint == nil, readInventory: { inv })
            if inv.error == nil {
                recentSnapshot = (ProcessInfo.processInfo.systemUptime, inv)
            } else {
                recentSnapshot = nil
            }
            if lockedFingerprint == nil, case let .present(fp, _) = snap {
                lockedFingerprint = fp
            }
            return snap
        },
        command: { timeout in
            var usedRecent = false
            let res = executeEjectCommand(
                volume,
                timeout: timeout,
                cancellation: cancellation,
                expectedPhysicalFingerprint: lockedFingerprint,
                readInventory: {
                    if !usedRecent, let cached = recentSnapshot,
                       ProcessInfo.processInfo.systemUptime - cached.time <= 0.75 {
                        usedRecent = true
                        return cached.inventory
                    }
                    return Inventory.read(timeout: 15)
                }
            )
            recentSnapshot = nil
            return res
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
