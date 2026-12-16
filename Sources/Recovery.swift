// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Only remember restrictive choices. A UUID can be cloned, so it must
/// never serve as authorization to write or as a live attachment handle.
struct NTFSPreferences {
    enum Mode: String, CaseIterable {
        case automatic, readOnly, manual
    }
    static let defaultsKey = "ntfsAutomountRestrictions"
    private(set) var saved: [String: String]
    private var sessions: [String: Mode] = [:]

    init(saved: [String: String] = [:]) { self.saved = saved }

    static func persistentKey(_ v: Volume) -> String? {
        guard v.ntfs, !v.uuid.isEmpty, let token = ntfsMountToken(v) else { return nil }
        return token.uppercased()
    }

    static func hasClone(_ selected: Volume, in volumes: [Volume]) -> Bool {
        guard let key = persistentKey(selected) else { return false }
        return volumes.contains { $0.identity != selected.identity && persistentKey($0) == key }
    }

    func mode(_ v: Volume) -> Mode {
        guard v.ntfs else { return .automatic }
        if let key = Self.persistentKey(v), let raw = saved[key] {
            return Mode(rawValue: raw) ?? .manual
        }
        return sessions[v.identity] ?? .automatic
    }

    mutating func set(_ newMode: Mode, for v: Volume) {
        guard v.ntfs else { return }
        if let key = Self.persistentKey(v) {
            saved[key] = newMode == .automatic ? nil : newMode.rawValue
        } else {
            sessions[v.identity] = newMode == .automatic ? nil : newMode
        }
    }

    mutating func forgetSessions(_ ids: Set<String>) {
        for id in ids { sessions.removeValue(forKey: id) }
    }

    func eligible(_ v: Volume, writerReady: Bool) -> Bool {
        guard v.canMount, !v.internalDisk else { return false }
        switch mode(v) {
        case .manual: return false
        case .readOnly: return !v.mounted
        case .automatic:
            return !v.mounted || (v.ntfs && v.accessKnown && v.readOnly && writerReady)
        }
    }
}

func isNativeReadOnlyNTFS(_ record: MountedFilesystem, volume: Volume) -> Bool {
    record.kind == "ntfs" && record.path == volume.mount && !record.writable
        && bsdDeviceFromMountSource(record.source) == volume.id
}

/// Sleep work has a hard deadline. Only a confirmed result before the snapshot
/// may authorize automatic reopening. A late callback cannot change the plan.
final class SleepReleaseTracker {
    private let lock = NSLock()
    private var results = [String: Reply]()

    func finish(_ whole: String, _ reply: Reply) {
        lock.lock()
        defer { lock.unlock() }
        results[whole] = reply
    }

    func plan(for mounted: [Volume], suppressed: Set<String>) -> (pending: Set<String>, writable: Set<String>, blocked: [String: String]) {
        lock.lock()
        let snapshot = results
        lock.unlock()
        var pending = Set<String>(), writable = Set<String>()
        var blocked = [String: String]()
        for v in mounted where v.mounted {
            guard let result = snapshot[v.whole], result.ok, result.uncertain != true else {
                blocked[v.identity] = snapshot[v.whole]?.message ?? L("ntfs.handoff.unmount_unconfirmed", "Volume unmount is not confirmed. Do not disconnect the drive.")
                continue
            }
            pending.insert(v.identity)
            if v.ntfs && v.accessKnown && !v.readOnly && !suppressed.contains(v.identity) {
                writable.insert(v.identity)
            }
        }
        return (pending, writable, blocked)
    }
}

/// Change one mounted NTFS volume without ejecting its siblings. Only
/// release our authenticated export or a verified read-only system mount.
struct NTFSReleaseOperations {
    var current: (Volume) -> Volume? = validatedVolume
    var ownsExport: (Volume) -> Bool = { v in
        guard let receipt = localNTFSReceipt(v.id) else { return false }
        return receipt.identity == v.identity && receipt.path == v.mount
            && isValidNTFSMountPath(v.mount, for: v)
    }
    var nativeMount: (Volume) -> Bool = { v in
        mountedFilesystems().contains { record in
            isNativeReadOnlyNTFS(record, volume: v)
        }
    }
    var drain: (Volume) -> Reply = { unmountLocalNTFSWithDrain($0) }
    var releaseNative: (Volume) -> CommandResult = { unmountWithArbitration($0.id, timeout: 30) }
    var restore: (Volume) -> Reply = { mountNative($0, readOnly: true) }
    var wait: () -> Void = { Thread.sleep(forTimeInterval: 0.2) }
}

func releaseNTFSVolume(_ selected: Volume, restoreReadOnly: Bool, ops: NTFSReleaseOperations = .init()) -> Reply {
    func live() -> Volume? {
        guard let v = ops.current(selected), v.identity == selected.identity, v.whole == selected.whole,
              v.ntfs, v.canMount, !v.internalDisk, !v.devicePath.isEmpty, v.size > 0,
              validWholeDisk(v.whole), validDevice(v.id), v.id == v.whole || v.id.hasPrefix(v.whole + "s"),
              (UInt64(v.mediaSession) ?? 0) > 0, !isMetadataPartition(v.content) else { return nil }
        return v
    }
    let changed = Reply(ok: false, message: L("ntfs.unmount.other_volume", "Another volume was detected at the mount point."), code: ReplyCode.unsupported)
    let uncertain = Reply(ok: false, message: L("ntfs.handoff.unmount_unconfirmed", "Volume unmount is not confirmed. Do not disconnect the drive."), uncertain: true, code: ReplyCode.uncertain)
    guard let v = live(), v.mount == selected.mount, v.mount.hasPrefix("/Volumes/"),
          v.accessKnown, selected.accessKnown, v.readOnly == selected.readOnly else { return changed }
    if ops.ownsExport(v) {
        let result = ops.drain(v)
        guard result.ok, result.uncertain != true else { return result }
    } else if !restoreReadOnly, v.readOnly, ops.nativeMount(v) {
        let result = ops.releaseNative(v)
        if result.timedOut { return uncertain }
        guard result.code == 0 else { return Reply(ok: false, message: explain(result)) }
    } else {
        return changed
    }
    for attempt in 0..<15 {
        guard let after = live() else { return uncertain }
        if !after.mounted {
            if !restoreReadOnly {
                return Reply(ok: true, message: L("ntfs.unmount.ok", "NTFS volume unmounted."), code: ReplyCode.ok)
            }
            let result = ops.restore(after)
            guard result.ok, result.uncertain != true else { return result }
            guard let check = live(), check.mounted, check.accessKnown, check.readOnly,
                  ops.nativeMount(check) else { return uncertain }
            return result
        }
        guard after.mount == v.mount else { return uncertain }
        if attempt < 14 { ops.wait() }
    }
    return uncertain
}

/// A bounded queue for arrivals, delayed filesystem discovery and transient failures.
/// It never remounts an intentionally ejected disk or retries an ambiguous operation.
struct AutoMountQueue {
    struct Entry {
        var attempts = 0
        var due = 0.0
    }

    var entries: [String: Entry] = [:]
    private var eligibility: [String: Bool] = [:]

    mutating func observe(_ volumes: [Volume], writerReady: Bool, suppressed: Set<String>, now: Double, preferences: NTFSPreferences = .init()) {
        let ids = Set(volumes.map(\.identity))
        entries = entries.filter { ids.contains($0.key) && !suppressed.contains($0.key) }
        eligibility = eligibility.filter { ids.contains($0.key) }
        for v in volumes {
            let eligible = !suppressed.contains(v.identity) && preferences.eligible(v, writerReady: writerReady)
            if eligible && eligibility[v.identity] != true {
                entries[v.identity] = Entry(due: now)
            }
            if !eligible {
                entries.removeValue(forKey: v.identity)
            }
            eligibility[v.identity] = eligible
        }
    }

    mutating func next(_ volumes: [Volume], excluding: Set<String>, now: Double) -> Volume? {
        guard let v = volumes.first(where: { v in
            !excluding.contains(v.whole) && entries[v.identity].map { $0.due <= now } == true
        }) else {
            return nil
        }
        entries[v.identity]?.attempts += 1
        entries[v.identity]?.due = .infinity
        return v
    }

    mutating func complete(_ identity: String, reply: Reply, now: Double) {
        guard let entry = entries[identity] else { return }
        if !reply.ok && reply.retryable == true && reply.uncertain != true && entry.attempts < 3 {
            entries[identity]?.due = now + (entry.attempts == 1 ? 5 : 20)
        } else {
            entries.removeValue(forKey: identity)
        }
    }

    mutating func recordExternalAttempt(_ identity: String, reply: Reply, now: Double) {
        eligibility[identity] = true
        if !reply.ok && reply.retryable == true && reply.uncertain != true {
            let attempts = (entries[identity]?.attempts ?? 0) + 1
            if attempts < 3 {
                entries[identity] = Entry(attempts: attempts, due: now + (attempts == 1 ? 5 : 20))
            } else {
                entries.removeValue(forKey: identity)
            }
        } else {
            entries.removeValue(forKey: identity)
        }
    }

    mutating func forget(_ identities: Set<String>) {
        for id in identities {
            entries.removeValue(forKey: id)
            eligibility.removeValue(forKey: id)
        }
    }
}

struct MountEnvironment {
    var validate: (Volume) -> Volume? = validatedVolume
    var command: ([String]) -> CommandResult = { run("/usr/sbin/diskutil", $0) }
    var wait: () -> Void = { Thread.sleep(forTimeInterval: 0.25) }
    var volumeInfo: (Volume) -> [String: Any]? = { plist(["info", "-plist", $0.id], timeout: 10) }
}

func mountNative(_ volume: Volume, readOnly: Bool, environment env: MountEnvironment = .init()) -> Reply {
    guard let validated = env.validate(volume), !validated.locked else {
        return Reply(
            ok: false,
            message: L("recovery.ineligible", "Drive changed, is locked, or requires a driver. Mount stopped."),
            code: ReplyCode.unsupported
        )
    }
    if validated.hasLegacyExport {
        return Reply(ok: false, message: diskPilotConflictMessage, code: ReplyCode.busy)
    }
    let current = validated.fs.isEmpty && !validated.unpartitionedPlaceholder
        ? enrichFilesystemType(validated, volumeInfo: env.volumeInfo(validated))
        : validated
    guard current.supported else {
        return Reply(
            ok: false,
            message: L("recovery.ineligible", "Drive changed, is locked, or requires a driver. Mount stopped."),
            code: ReplyCode.unsupported
        )
    }
    if current.mounted {
        return Reply(
            ok: current.accessKnown && (!readOnly || current.readOnly),
            message: current.accessKnown
                ? L("recovery.mounted_status", "\"%@\": %@.", current.name, current.accessLabel)
                : L("recovery.access_unconfirmed", "Access mode is not confirmed yet."),
            code: current.accessKnown && (!readOnly || current.readOnly) ? ReplyCode.ok : ReplyCode.uncertain
        )
    }

    let result = env.command(mountArguments(current, readOnly: readOnly))
    if result.timedOut {
        return Reply(ok: false, message: explain(result), uncertain: true, code: ReplyCode.uncertain)
    }

    func verify(_ onlyRead: Bool) -> Volume? {
        for index in 0..<12 {
            guard let v = env.validate(volume) else { return nil }
            if v.mounted && v.accessKnown {
                return (!onlyRead || v.readOnly) ? v : nil
            }
            if index < 11 { env.wait() }
        }
        return nil
    }

    if result.code == 0 {
        guard let v = verify(readOnly || current.ntfs) else {
            return Reply(
                ok: false,
                message: L("recovery.mount_unconfirmed", "macOS accepted the request, but mount and access mode were not confirmed. Remount paused."),
                uncertain: true,
                code: ReplyCode.uncertain
            )
        }
        let base = L("recovery.mounted_status", "\"%@\": %@.", v.name, v.accessLabel)
        let suffix = (!readOnly && v.ntfs && v.readOnly)
            ? L("recovery.ntfs_ro_suffix", " NTFS write is unavailable; you can copy files to your Mac.")
            : ""
        return Reply(ok: true, message: base + suffix, code: ReplyCode.ok)
    }

    if !readOnly && !current.ntfs && !busyResult(result),
       let checked = env.validate(volume),
       !checked.mounted {
        let fallback = env.command(["mount", "readOnly", checked.id])
        if fallback.timedOut {
            return Reply(ok: false, message: explain(fallback), uncertain: true, code: ReplyCode.uncertain)
        }
        if fallback.code == 0, let v = verify(true) {
            return Reply(
                ok: false,
                message: L("recovery.ro_fallback", "\"%@\" was mounted read-only after normal mount failed. Back up important data.", v.name),
                code: ReplyCode.readOnlyFallback
            )
        }
        return Reply(
            ok: false,
            message: L("recovery.ro_fallback_failed", "%@\nRead-only mount: %@", explain(result), explain(fallback))
        )
    }
    return Reply(
        ok: false,
        message: explain(result),
        retryable: busyResult(result),
        code: busyResult(result) ? ReplyCode.busy : nil
    )
}

/// A DMG, a legacy DiskPilot export and an unrelated share are not our driver.
/// Only inspect the kernel table. Probing a dead mount can block indefinitely.
func ntfsSetupBlockers(_ records: [MountedFilesystem]) -> [String] {
    Set(records.compactMap { record -> String? in
        guard record.path.hasPrefix("/Volumes/MountBridge-"), !record.path.dropFirst("/Volumes/".count).contains("/") else { return nil }
        let fuse = ["macfuse", "osxfuse", "fuse", "fusefs"].contains(record.kind) || record.kind.hasPrefix("macfuse_")
        return fuse || localNTFSRecord(record, path: record.path) ? record.path : nil
    }).sorted()
}

func ntfsSetupBlockedMessage(_ paths: [String]) -> String {
    [L("ntfs.mount.path_busy", "A previous NTFS mount is still busy."),
     L("ui.ntfs.unmount", "Unmount volume") + " · " + L("ui.button.refresh", "Refresh")]
        .joined(separator: "\n") + "\n" + paths.joined(separator: "\n")
}
