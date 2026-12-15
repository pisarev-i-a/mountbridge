// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A bounded queue for arrivals, delayed filesystem discovery and transient failures.
/// It never remounts an intentionally ejected disk or retries an ambiguous operation.
struct AutoMountQueue {
    struct Entry {
        var attempts = 0
        var due = 0.0
    }

    var entries: [String: Entry] = [:]
    private var eligibility: [String: Bool] = [:]

    mutating func observe(_ volumes: [Volume], writerReady: Bool, suppressed: Set<String>, now: Double) {
        let ids = Set(volumes.map(\.identity))
        entries = entries.filter { ids.contains($0.key) && !suppressed.contains($0.key) }
        eligibility = eligibility.filter { ids.contains($0.key) }
        for v in volumes {
            let eligible = v.canMount
                && !suppressed.contains(v.identity)
                && (!v.mounted || (v.ntfs && v.accessKnown && v.readOnly && writerReady))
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
            ok: current.accessKnown,
            message: current.accessKnown
                ? L("recovery.mounted_status", "\"%@\": %@.", current.name, current.accessLabel)
                : L("recovery.access_unconfirmed", "Access mode is not confirmed yet."),
            code: current.accessKnown ? ReplyCode.ok : ReplyCode.uncertain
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
