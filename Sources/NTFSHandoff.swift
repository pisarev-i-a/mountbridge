// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

struct NTFSHandoffOperations {
    var request: (Volume) -> Reply
    var validate: (Volume) -> Volume?
    var unmount: (Volume) -> CommandResult
    var restore: (Volume) -> Reply
    var wait: () -> Void
    var journalNote: (Volume, Date) -> String?
    var waitReplay: (Volume) -> Bool
    var waitReplayProgress: ((Volume, ((String) -> Void)?) -> Bool)?

    init(
        request: @escaping (Volume) -> Reply = {
            helperCall(Request(
                action: "mount",
                device: $0.id,
                identity: $0.identity,
                cacheMode: NTFSCacheMode.preferred.rawValue
            ))
        },
        validate: @escaping (Volume) -> Volume? = validatedVolume,
        unmount: @escaping (Volume) -> CommandResult = { unmountWithArbitration($0.id, timeout: 30) },
        restore: @escaping (Volume) -> Reply = { mountNative($0, readOnly: true) },
        wait: @escaping () -> Void = { Thread.sleep(forTimeInterval: 0.2) },
        journalNote: @escaping (Volume, Date) -> String? = { ntfsJournalNote($0.id, since: $1) },
        waitReplay: ((Volume) -> Bool)? = nil,
        waitReplayProgress: ((Volume, ((String) -> Void)?) -> Bool)? = nil
    ) {
        self.request = request
        self.validate = validate
        self.unmount = unmount
        self.restore = restore
        self.wait = wait
        self.journalNote = journalNote
        if let waitReplay {
            self.waitReplay = waitReplay
            self.waitReplayProgress = waitReplayProgress
        } else {
            self.waitReplay = { waitForActiveNTFSReplay($0.id, timeout: 120) }
            self.waitReplayProgress = waitReplayProgress ?? {
                waitForActiveNTFSReplay($0.id, timeout: 120, progress: $1)
            }
        }
    }
}

/// Legacy text marker kept for backward compatibility with older protocol v5 helpers.
/// Protocol v6 helpers emit structured `Reply(code: ReplyCode.journalProgress)`.
let ntfsJournalProgressMarker = "Очистка журнала NTFS продолжается"
let ntfsJournalRounds = 12

private func statusSearchDirectories(primary: String) -> [String] {
    if primary == "/var/run/local.mountbridge" {
        return ["/var/db/local.mountbridge", "/var/run/local.mountbridge"]
    }
    return [primary]
}

private func isRootOwnedSafeDirectory(_ directory: String) -> Bool {
    var parent = stat()
    guard lstat(directory, &parent) == 0,
          parent.st_uid == 0,
          (parent.st_mode & S_IFMT) == S_IFDIR,
          (parent.st_mode & 0o022) == 0 else {
        return false
    }
    return true
}

func waitForActiveNTFSReplay(
    _ device: String,
    timeout: Double = 120,
    directory: String = "/var/run/local.mountbridge",
    progress: ((String) -> Void)? = nil
) -> Bool {
    guard validDevice(device) else { return false }
    guard isRootOwnedSafeDirectory(directory) else { return false }

    let lockPath = directory + "/replay-\(device).lock"
    let statusDirs = statusSearchDirectories(primary: directory)

    func replayLocked() -> Bool {
        let fd = Darwin.open(lockPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    func statusIsRunning() -> Bool {
        for dir in statusDirs where isRootOwnedSafeDirectory(dir) {
            let statusPath = dir + "/replay-\(device).json"
            let fd = Darwin.open(statusPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0,
                  st.st_uid == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size > 0,
                  st.st_size <= 4096 else {
                continue
            }
            var bytes = [UInt8](repeating: 0, count: Int(st.st_size))
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard n == bytes.count,
                  let obj = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any] else {
                continue
            }
            return (obj["state"] as? String) == "running"
        }
        return false
    }

    guard replayLocked() && statusIsRunning() else { return false }
    let started = ProcessInfo.processInfo.systemUptime
    let deadline = started + timeout
    var lastReport = started - 2.0
    while ProcessInfo.processInfo.systemUptime < deadline {
        if !replayLocked() { return true }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastReport >= 2.0 {
            lastReport = now
            let elapsed = max(1, Int(now - started))
            progress?(L("ntfs.replay.in_progress", "Replaying pending Windows NTFS journal… (%ds)", elapsed))
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return !replayLocked()
}

private func isJournalProgressReply(_ reply: Reply) -> Bool {
    reply.code == ReplyCode.journalProgress || reply.message.contains(ntfsJournalProgressMarker)
}

private func extractPercentFragment(from text: String) -> String? {
    guard let range = text.range(of: #"\b[0-9]{1,3}%"#, options: .regularExpression) else {
        return nil
    }
    return String(text[range])
}

func mountNTFSWithHandoff(
    _ volume: Volume,
    operations ops: NTFSHandoffOperations = .init(),
    progress: ((String) -> Void)? = nil
) -> Reply {
    let startedAt = Date()
    var activeOps = ops
    if let progress {
        if let progressWait = ops.waitReplayProgress {
            activeOps.waitReplay = { target in
                progressWait(target, progress)
            }
        } else {
            let baseWaitReplay = ops.waitReplay
            activeOps.waitReplay = { target in
                progress(L("ntfs.replay.in_progress", "Replaying pending Windows NTFS journal… (%ds)", 1))
                return baseWaitReplay(target)
            }
        }
    }
    var reply = mountNTFSRound(volume, operations: activeOps)
    var rounds = 1
    while !reply.ok, reply.uncertain != true, isJournalProgressReply(reply), rounds < ntfsJournalRounds {
        progress?(reply.message)
        rounds += 1
        reply = mountNTFSRound(volume, operations: activeOps)
    }
    if !reply.ok, reply.uncertain != true, isJournalProgressReply(reply) {
        // Bounded automatic rounds stopped; never leave a misleading "continuing automatically..." banner stuck.
        if let pct = extractPercentFragment(from: reply.message) {
            reply.message = L(
                "ntfs.journal.paused",
                "NTFS journal cleanup did not finish yet (%@). Select “Enable Write” to continue.",
                pct
            )
        } else {
            reply.message = L(
                "ntfs.journal.paused_generic",
                "NTFS journal cleanup did not finish yet. Select “Enable Write” to continue."
            )
        }
        reply.retryable = true
        reply.code = ReplyCode.journalProgress
    }
    if reply.ok, let note = ops.journalNote(volume, startedAt) {
        reply.message += "\n" + note
        reply.code = ReplyCode.journalRecovered
    }
    return reply
}

/// Volumes whose recorded write failure is out of date: the same volume
/// (same identity) is now mounted with confirmed write access.
func writableAgain(_ failed: [String: String], volumes: [Volume]) -> [String] {
    volumes.filter {
        failed[$0.identity] != nil && $0.mounted && $0.accessKnown && !$0.readOnly && !$0.hasConnectionIssue
    }.map(\.identity)
}

/// kind "clear": an unreplayable journal was emptied (notes before 1.6 have no kind).
/// kind "replay": pending Windows changes were applied with an undo journal (1.6+).
struct NTFSJournalNote: Codable {
    var device: String
    var time: Int
    var bytes: Int64
    var kind: String?
    var writes: Int64?
}

func ntfsJournalNoteMessage(_ note: NTFSJournalNote) -> String {
    if note.kind == "replay" {
        return L(
            "ntfs.journal.note.replay",
            "Windows did not cleanly finish writing to this drive. MountBridge replayed its pending NTFS journal entries (blocks updated: %lld) and verified the volume. Original bytes were saved in an undo journal.",
            note.writes ?? 0
        )
    }
    return L(
        "ntfs.journal.note.clear",
        "The NTFS journal was damaged and contained no pending Windows data. MountBridge cleared it automatically; your files were not modified."
    )
}

/// Root-owned note written by ntfs-preflight after it recovered a journal.
func ntfsJournalNote(
    _ device: String,
    now: Date = Date(),
    since: Date? = nil,
    directory: String = "/var/run/local.mountbridge"
) -> String? {
    guard validDevice(device) else { return nil }
    for dir in statusSearchDirectories(primary: directory) where isRootOwnedSafeDirectory(dir) {
        let fd = Darwin.open(dir + "/journal-\(device).json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { continue }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              st.st_uid == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_mode & 0o022) == 0,
              st.st_size > 0,
              st.st_size <= 4096 else {
            continue
        }
        var bytes = [UInt8](repeating: 0, count: Int(st.st_size))
        let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard n == bytes.count,
              let note = try? JSONDecoder().decode(NTFSJournalNote.self, from: Data(bytes)),
              note.device == device,
              abs(now.timeIntervalSince1970 - Double(note.time)) <= 120 else {
            continue
        }
        if let since, Double(note.time) < since.timeIntervalSince1970 - 2 {
            continue
        }
        return ntfsJournalNoteMessage(note)
    }
    return nil
}

/// Handles FSKit read-only mount handoff and detached replay waiting cleanly.
private func mountNTFSRound(_ volume: Volume, operations ops: NTFSHandoffOperations) -> Reply {
    func request(_ v: Volume) -> Reply {
        let reply = ops.request(v)
        guard reply.notStarted == true, reply.uncertain != true,
              let detached = current(), !detached.mounted else { return reply }
        var fallback = ops.restore(detached)
        fallback.message = reply.message + "\n" + fallback.message
        fallback.ok = false
        fallback.code = ReplyCode.notStarted
        return fallback
    }

    func current() -> Volume? {
        guard let v = ops.validate(volume),
              v.identity == volume.identity,
              v.whole == volume.whole,
              v.ntfs, !v.hasLegacyExport,
              !v.internalDisk,
              !v.locked,
              validDevice(v.id),
              validDevice(v.whole),
              v.mount != "/",
              !v.mount.hasPrefix("/System/") else {
            return nil
        }
        return v
    }

    guard !volume.hasLegacyExport else {
        return Reply(ok: false, message: diskPilotConflictMessage, code: ReplyCode.busy)
    }
    let first = request(volume)

    // Wait for an active replay worker even when the volume started unmounted (not just after RO handoff).
    if !first.ok, first.uncertain == true, ops.waitReplay(volume) {
        if let refreshed = current(), !refreshed.mounted {
            return request(refreshed)
        }
    }

    let preflightBusy = first.message.contains("Cannot read NTFS metadata: Resource busy")
    guard !first.ok,
          first.uncertain != true,
          first.permissionRequired != true,
          !isJournalProgressReply(first),
          preflightBusy else {
        return first
    }

    guard let before = current(), before.mounted, before.accessKnown, before.readOnly,
          before.mount == volume.mount, before.mount.hasPrefix("/Volumes/"),
          before.fs.lowercased() == "ntfs", !isValidNTFSMountPath(before.mount, for: before) else {
        return first
    }

    let result = ops.unmount(before)
    guard result.code == 0, !result.timedOut else {
        return Reply(
            ok: false,
            message: L("ntfs.handoff.unmount_failed", "Could not release the system read-only NTFS mount. %@", explain(result)),
            retryable: busyResult(result),
            uncertain: result.timedOut,
            code: result.timedOut ? ReplyCode.uncertain : (busyResult(result) ? ReplyCode.busy : nil)
        )
    }

    for i in 0..<25 {
        guard let after = current() else {
            return Reply(
                ok: false,
                message: L("ntfs.handoff.device_changed", "Device changed after unmount; NTFS write mount was not started.")
            )
        }
        if !after.mounted {
            let reply = request(after)
            if !reply.ok && reply.uncertain == true && ops.waitReplay(after),
               let refreshed = current(), !refreshed.mounted {
                return request(refreshed)
            }
            return reply
        }
        if i < 24 { ops.wait() }
    }

    return Reply(
        ok: false,
        message: L("ntfs.handoff.unmount_unconfirmed", "macOS has not confirmed volume unmount yet. Remount paused; do not disconnect the drive."),
        uncertain: true,
        code: ReplyCode.uncertain
    )
}

/// The CLI accepts only a complete attachment from --inventory. Neither a
/// recycled BSD name nor a second copy of the same volume is a valid target.
func ntfsCommand(
    _ args: [String],
    inventory: () -> Inventory = { Inventory.read() },
    status: () -> Reply = ntfsServiceStatus,
    mount: (Volume) -> Reply = { mountNTFSWithHandoff($0) },
    unmount: (Volume) -> Reply = { unmountLocalNTFSWithDrain($0) }
) -> Reply {
    guard args.count == 4, ["--ntfs-mount", "--ntfs-unmount"].contains(args[0]),
          validDevice(args[1]), args[2] == "-" || UUID(uuidString: args[2]) != nil,
          let session = UInt64(args[3]), session != 0, String(session) == args[3] else {
        return Reply(ok: false, message: "Usage: --ntfs-mount|--ntfs-unmount ID UUID_OR_DASH MEDIA_SESSION (from --inventory)")
    }
    let snapshot = inventory()
    let matches = snapshot.volumes.filter { v in
        // A dash is an explicit request for a volume without a UUID.
        // Never let it match a UUID-bearing volume or a different attachment.
        if args[2] == "-" {
            let knownMap = ["FDisk_partition_scheme", "GUID_partition_scheme", "Apple_partition_scheme"].contains(v.partitionScheme)
            return v.uuid.isEmpty && (knownMap || v.id == v.whole)
                && v.id == args[1] && v.mediaSession == args[3]
                && ntfsMountToken(v) == "session-\(args[3])-\(args[1])"
        }
        return v.uuid.caseInsensitiveCompare(args[2]) == .orderedSame
    }
    guard snapshot.error == nil, matches.count == 1, let v = matches.first,
          v.id == args[1], v.mediaSession == args[3], snapshot.wholes.contains(v.whole),
          validDevice(v.whole), v.id == v.whole || v.id.hasPrefix(v.whole + "s"),
          v.ntfs, v.canMount, !isMetadataPartition(v.content), !v.internalDisk, v.size > 0, !v.devicePath.isEmpty,
          !v.mounted || v.mount.hasPrefix("/Volumes/") else {
        return Reply(ok: false, message: "No unique eligible NTFS attachment. Refresh --inventory and check DiskPilot.")
    }
    if args[0] == "--ntfs-unmount" {
        guard isValidNTFSMountPath(v.mount, for: v) else {
            return Reply(ok: false, message: "This volume is not mounted by MountBridge.")
        }
        return unmount(v)
    }
    guard !v.mounted || (v.accessKnown && v.readOnly && !isValidNTFSMountPath(v.mount, for: v)) else {
        return Reply(ok: false, message: "Volume already mounted or access mode unknown.")
    }
    let service = status()
    guard service.ok else { return service }
    guard service.backendKind == NTFSBackendKind.localNFS else {
        return Reply(ok: false, message: "This command requires MountBridge NFS.")
    }
    return mount(v)
}
