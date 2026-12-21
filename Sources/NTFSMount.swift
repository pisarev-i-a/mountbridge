// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// Retains the exact foreground driver process we started instead of trusting the
/// exit status of a daemonizing parent. An existing mounted filesystem is never killed.
final class NTFSDriverJob {
    let device: String
    let cacheMode: String
    let process = Process()
    private let pipe = Pipe()
    private let lock = NSLock()
    private var output = Data()
    private var drained = false

    init(device: String, mediaSession: String, mount: String, uid: uid_t, readOnly: Bool, cacheMode: String = "safe") throws {
        self.device = device
        self.cacheMode = (cacheMode == "fast") ? "fast" : "safe"

        let helperDir = resolvedHelperDirectory
        let executablePath = helperDir + "/bin/ntfs-3g-nfs"
        guard isTrustedRootOwnedFile(path: executablePath),
              isTrustedRootOwnedFile(path: helperDir + "/bin/mb-guard"),
              hasLocalNTFSBridge(helperDir: helperDir, runningAsRoot: true) else {
            throw NSError(
                domain: "io.github.mountbridge.ntfs",
                code: Int(EACCES),
                userInfo: [
                    NSLocalizedDescriptionKey: L(
                        "ntfs.status.missing_components",
                        "NTFS write components are missing."
                    )
                ]
            )
        }
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = [
            device,
            mount,
            "-o",
            ntfsLocalMountOptions(uid: uid, readOnly: readOnly),
        ]

        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "HOME": "/var/root",
        ]
        env["MB_MEDIA_SESSION"] = mediaSession
        if !hasOpenNTFSBridge(helperDir: helperDir, runningAsRoot: true), let server = discoverFuseTServer() {
            env["FUSE_NFSSRV_PATH"] = server
        }
        env["MB_CACHE_MODE"] = self.cacheMode
        process.environment = env
        try configureAndLaunch(trackInDriverJobs: true)
    }

    init(testingExecutable: URL, arguments: [String], device: String = "test") throws {
        self.device = device
        self.cacheMode = "safe"
        process.executableURL = testingExecutable
        process.arguments = arguments
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
        try configureAndLaunch(trackInDriverJobs: false)
    }

    private func configureAndLaunch(trackInDriverJobs: Bool) throws {
        process.standardOutput = pipe
        process.standardError = pipe

        let readHandle = pipe.fileHandleForReading
        readHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.lock.lock()
            if !self.drained {
                self.appendOutputLocked(data)
            }
            self.lock.unlock()
        }

        process.terminationHandler = { [weak self] _ in
            guard let self else {
                readHandle.readabilityHandler = nil
                return
            }
            self.lock.lock()
            self.drainRemainingLocked()
            self.lock.unlock()
            if trackInDriverJobs {
                removeDriverJobIfMatching(self, for: self.device)
            }
        }

        do {
            try process.run()
        } catch {
            readHandle.readabilityHandler = nil
            try? pipe.fileHandleForWriting.close()
            try? readHandle.close()
            throw error
        }
        // Close parent's write end immediately so EOF is observed cleanly when child exits.
        try? pipe.fileHandleForWriting.close()
    }

    private func appendOutputLocked(_ data: Data) {
        guard !data.isEmpty else { return }
        output.append(data)
        if output.count > 16384 {
            output = Data(output.suffix(16384))
        }
    }

    private func drainRemainingLocked() {
        guard !drained else { return }
        drained = true
        let remaining = pipe.fileHandleForReading.readDataToEndOfFile()
        appendOutputLocked(remaining)
        pipe.fileHandleForReading.readabilityHandler = nil
    }

    var diagnostics: String {
        lock.lock()
        defer { lock.unlock() }
        if !process.isRunning {
            drainRemainingLocked()
        }
        return decodeUTF8Tail(output)
    }
}

private let driverJobsLock = NSLock()
var driverJobs: [String: NTFSDriverJob] = [:]

private let permissionDeniedLock = NSLock()
var permissionDeniedVolume: Volume?

let helperDeviceLocks = DeviceLockPool()

func activeDriverJob(for device: String) -> NTFSDriverJob? {
    driverJobsLock.lock()
    defer { driverJobsLock.unlock() }
    guard let job = driverJobs[device] else { return nil }
    if !job.process.isRunning {
        driverJobs.removeValue(forKey: device)
        return nil
    }
    return job
}

func setDriverJob(_ job: NTFSDriverJob?, for device: String) {
    driverJobsLock.lock()
    defer { driverJobsLock.unlock() }
    if let job {
        driverJobs[device] = job
    } else {
        driverJobs.removeValue(forKey: device)
    }
}

func removeDriverJobIfMatching(_ job: NTFSDriverJob, for device: String) {
    driverJobsLock.lock()
    defer { driverJobsLock.unlock() }
    if driverJobs[device] === job {
        driverJobs.removeValue(forKey: device)
    }
}

func currentDriverPID(for device: String) -> Int32? {
    activeDriverJob(for: device)?.process.processIdentifier
}

var ntfsPermissionMessage: String {
    L(
        "ntfs.permission.denied",
        "macOS denied MountBridge NTFS helper access to the drive. Enable Full Disk Access for MountBridge NTFS in Privacy & Security settings. Refresh the drive list and select Enable Write."
    )
}

func ntfsPermissionDenied(_ result: CommandResult) -> Bool {
    let lower = result.text.lowercased()
    return result.code != 0
        && !result.timedOut
        && (lower.contains("operation not permitted") || lower.contains("permission denied"))
}

/// Checks whether a mb-guard / NTFS driver instance is still active for `device`,
/// surviving MountBridgeHelper restarts via both the flock file and PID+start-time receipt.
func isGuardAlive(
    device: String,
    receipt: NTFSLocalMount?,
    jobRunning: () -> Bool,
    lockHeld: (String) -> Bool,
    pidStartTime: (Int32) -> (sec: UInt64, usec: UInt64)?
) -> Bool {
    if jobRunning() {
        return true
    }
    let bsd = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
    let lockPath = receipt?.lockPath ?? "/var/run/local.mountbridge/dev-\(bsd).lock"
    if lockHeld(lockPath) {
        return true
    }
    if let pid = receipt?.guardPID, pid > 1 {
        if let expectedSec = receipt?.guardStartSec, let expectedUsec = receipt?.guardStartUsec {
            if let actual = pidStartTime(pid), actual.sec == expectedSec && actual.usec == expectedUsec {
                return true
            }
        } else if kill(pid, 0) == 0 || errno == EPERM {
            return true
        }
    }
    return false
}

func isGuardAlive(device: String, receipt: NTFSLocalMount?) -> Bool {
    let bsd = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
    let devPath = "/dev/" + bsd
    return isGuardAlive(
        device: bsd,
        receipt: receipt,
        jobRunning: { activeDriverJob(for: devPath) != nil },
        lockHeld: { isDeviceLockHeld(at: $0, requireRootOwned: true) },
        pidStartTime: { processStartTime(pid: $0) }
    )
}

/// A live process is not proof of a live disk. Only an independently verified
/// clone may use a second path while another attachment holds the UUID.
func resolveNTFSMountDestination(
    for volume: Volume,
    receipts: [NTFSLocalMount],
    mounted: [MountedFilesystem],
    isAlive: (NTFSLocalMount) -> Bool,
    isAttached: (NTFSLocalMount) -> Bool = { receipt in
        guard let description = diskDescription(receipt.device) else { return false }
        let disk = Volume(description, whole: receipt.device)
        return disk.size > 0 && disk.identity == receipt.identity && isValidNTFSMountPath(receipt.path, for: disk)
    }
) -> String? {
    guard let token = ntfsMountToken(volume), validDevice(volume.id) else { return nil }
    // An older installation can still own the same disk. Never operate on
    // its mount or start another writer for that UUID, even after renumbering.
    guard !hasDiskPilotExport(volume, mounted: mounted) else { return nil }
    let primary = "/Volumes/MountBridge-" + token
    let alternate = primary + "-" + volume.id
    var hasClone = false
    for receipt in receipts {
        guard receipt.device == volume.id || receipt.path == primary ||
              receipt.path == primary + "-" + receipt.device else { continue }
        let inUse = mounted.contains { $0.path == receipt.path }
        guard inUse || isAlive(receipt) else { continue }
        // A guard still owns the raw device until its final flush completes,
        // including the window after the NFS mount vanishes or the helper restarts.
        if receipt.device == volume.id { return nil }
        guard isAttached(receipt) else { return nil }
        if receipt.path == primary { hasClone = true }
    }
    let destination = hasClone ? alternate : primary
    guard !mounted.contains(where: { $0.path == destination }) else { return nil }
    return destination
}

/// Tracks whether a mount at `destination` is a newly created mount rather than a
/// stale/dead NFS mount that was already present before the driver launched.
struct MountTransitionTracker {
    let priorFSID: (Int32, Int32)?
    private(set) var priorDisappeared: Bool = false

    init(priorMount: MountedFilesystem?) {
        if let priorMount {
            self.priorFSID = (priorMount.fsid0, priorMount.fsid1)
        } else {
            self.priorFSID = nil
        }
    }

    mutating func accept(currentMount: MountedFilesystem?) -> Bool {
        guard let currentMount else {
            if priorFSID != nil {
                priorDisappeared = true
            }
            return false
        }
        guard let prior = priorFSID else {
            return true
        }
        if priorDisappeared {
            return true
        }
        return currentMount.fsid0 != prior.0 || currentMount.fsid1 != prior.1
    }
}

/// Prepares an NTFS mount path without ever calling blocking `lstat` on a dead MountBridge NFS mount.
func prepareNTFSMountPoint(
    _ path: String,
    mounted: [MountedFilesystem],
    inspectPath: ((String) -> (exists: Bool, isRootDir: Bool)?)? = nil,
    removeDir: ((String) -> Bool)? = nil,
    occupiedByOther: Bool = false
) -> Bool {
    if occupiedByOther {
        return false
    }
    // Check MNT_NOWAIT mount table FIRST: never block in lstat() on a dead NFS mountpoint!
    if mounted.contains(where: { localNTFSRecord($0, path: path) }) {
        return true
    }
    if mounted.contains(where: { $0.path == path }) {
        return false
    }

    if let inspectPath {
        guard let info = inspectPath(path) else { return false }
        if !info.exists { return true }
        guard info.isRootDir else { return false }
        return removeDir?(path) ?? (rmdir(path) == 0)
    }

    var state = stat()
    if lstat(path, &state) != 0 {
        return errno == ENOENT
    }
    guard (state.st_mode & S_IFMT) == S_IFDIR, state.st_uid == 0 else {
        return false
    }
    return removeDir?(path) ?? (rmdir(path) == 0)
}

/// Ensures the mount directory exists for managed local NFS mounts without failing on EEXIST
/// when a dead/stale MountBridge NFS mount is already present for mb-guard to clean up.
func prepareLocalNTFSDirectory(
    _ path: String,
    usesLocalBridge: Bool,
    mounted: [MountedFilesystem],
    makeDir: ((String) -> Int32)? = nil
) -> Bool {
    guard usesLocalBridge else { return true }
    if mounted.contains(where: { localNTFSRecord($0, path: path) }) {
        return true
    }
    if let makeDir {
        return makeDir(path) == 0
    }
    if mkdir(path, 0o755) == 0 {
        return true
    }
    return errno == EEXIST && mountedFilesystems().contains(where: { localNTFSRecord($0, path: path) })
}

/// A native FSKit mount is performed by macOS. There is no long-running
/// ntfs-3g child and a macFUSE record is not proof of FSKit activation.
func mountFSKitNTFS(
    _ volume: Volume, path: String, readOnly: Bool,
    status: () -> Reply = { ntfsStatusReply() },
    prepare: (String) -> Bool = { mkdir($0, 0o755) == 0 },
    command: ([String]) -> CommandResult = { run("/sbin/mount", $0, timeout: 30) },
    snapshot: () -> [MountedFilesystem] = mountedFilesystems,
    validate: (Volume) -> Volume? = sameVolume,
    cleanup: (String) -> Void = { _ = rmdir($0) }
) -> Reply {
    let ready = status()
    guard ready.ok && ready.backendKind == NTFSBackendKind.fskit else {
        return ready.ok ? Reply(ok: false, message: L("ntfs.status.missing_components", "NTFS write components are missing.")) : ready
    }
    guard isValidNTFSMountPath(path, for: volume), validNTFSTarget(volume),
          let current = validate(volume), current.identity == volume.identity, !current.mounted,
          !snapshot().contains(where: { $0.path == path }), prepare(path) else {
        return Reply(ok: false, message: L("ntfs.mount.invalid_target", "Drive changed before mounting."))
    }
    let options = (readOnly ? "ro" : "rw") + ",nodev,nosuid"
    let result = command(["-F", "-k", "-t", "mbntfs", "-o", options, "/dev/" + volume.id, path])
    let records = snapshot()
    guard !result.timedOut, result.code == 0, let record = records.first(where: { $0.path == path }),
          record.kind == "mbntfs", bsdDeviceFromMountSource(record.source) == volume.id,
          validate(volume)?.identity == volume.identity, !(readOnly && record.writable) else {
        if !result.timedOut && result.code != 0 && !records.contains(where: { $0.path == path }) {
            cleanup(path)
            return Reply(ok: false, message: explainNTFSDriver(result.text), backendKind: NTFSBackendKind.fskit)
        }
        return Reply(ok: false, message: L("ntfs.driver.unconfirmed", "Refresh the list and do not disconnect the drive."),
                     uncertain: true, code: ReplyCode.uncertain, backendKind: NTFSBackendKind.fskit)
    }
    let ok = readOnly || record.writable
    return Reply(ok: ok, message: record.writable
        ? L("ntfs.driver.mounted_rw", "NTFS volume mounted for reading and writing.")
        : L("ntfs.driver.mounted_ro", "NTFS volume mounted read-only."),
        code: ok ? ReplyCode.ok : ReplyCode.readOnlyFallback, backendKind: NTFSBackendKind.fskit)
}

/// A new FSID alone is insufficient if the guard exited or the device was
/// replaced before the kernel finished publishing the NFS mount.
func confirmsLocalNTFSStart(
    _ volume: Volume, path: String, record: MountedFilesystem, readOnly: Bool,
    backend: String, live: Volume?, running: Bool
) -> Bool {
    guard running, let live, live.identity == volume.identity, live.size == volume.size,
          !live.hasLegacyExport, !live.internalDisk, !live.locked,
          isValidNTFSMountPath(path, for: volume), localNTFSRecord(record, path: path),
          !readOnly || !record.writable else { return false }
    return backend != NTFSBackendKind.localNFS || record.source.hasPrefix("</private/var/run/mbnfs.")
}

func startNTFSDriver(
    volume: Volume,
    mount: String,
    uid: uid_t,
    readOnly: Bool = false,
    cacheMode: String = "safe"
) -> Reply {
    let device = "/dev/" + volume.id
    if !ntfsUsesLocalBridge, let unavailable = ntfsBackendCircuit.unavailable {
        return Reply(ok: false, message: unavailable, code: ReplyCode.unsupported, backendKind: detectedNTFSBackendKind())
    }
    if activeDriverJob(for: device) != nil {
        return Reply(
            ok: false,
            message: L("ntfs.driver.already_running", "An NTFS operation is already running for this volume. Please refresh the list."),
            uncertain: true,
            code: ReplyCode.uncertain
        )
    }

    guard ntfsUsesLocalBridge else {
        return mountFSKitNTFS(volume, path: mount, readOnly: readOnly)
    }
    let backend = detectedNTFSBackendKind()
    func matchingMount(in snapshot: [MountedFilesystem]) -> MountedFilesystem? {
        snapshot.first { localNTFSRecord($0, path: mount) }
    }

    // Capture any pre-existing stale/dead NFS mount's f_fsid BEFORE launching the driver
    // so we never return false ok: true on a stale mount prior to mb-guard teardown.
    let initial = mountedFilesystems()
    guard !initial.isEmpty,
          !initial.contains(where: { $0.path == mount && !localNTFSRecord($0, path: mount) }) else {
        return Reply(ok: false, message: L("ntfs.mount.path_busy", "Close files on the previous NTFS mount, refresh, then try again."),
                     retryable: true, code: ReplyCode.busy)
    }
    var tracker = MountTransitionTracker(priorMount: matchingMount(in: initial))

    do {
        let job = try NTFSDriverJob(device: device, mediaSession: volume.mediaSession, mount: mount, uid: uid, readOnly: readOnly, cacheMode: cacheMode)
        setDriverJob(job, for: device)

        // Coordinate wait budget (35s = 175 * 0.2s) with mb-guard startup and dead-mount cleanup.
        for _ in 0..<175 {
            let snapshot = mountedFilesystems()
            let currentMount = matchingMount(in: snapshot)
            if !snapshot.isEmpty, tracker.accept(currentMount: currentMount), let record = currentMount {
                guard snapshot.filter({ $0.path == mount }).count == 1,
                      confirmsLocalNTFSStart(volume, path: mount, record: record, readOnly: readOnly,
                                            backend: backend, live: sameVolume(volume), running: job.process.isRunning) else {
                    return Reply(ok: false,
                                 message: L("ntfs.driver.unconfirmed", "NTFS mount status is not confirmed yet. Refresh the list and do not disconnect the drive."),
                                 uncertain: true, code: ReplyCode.uncertain, backendKind: backend)
                }
                let ok = readOnly || record.writable
                let msg = record.writable
                    ? L("ntfs.driver.mounted_rw", "NTFS volume mounted for reading and writing.")
                    : L("ntfs.driver.mounted_ro", "NTFS volume mounted read-only.")
                return Reply(ok: ok, message: msg, code: ok ? ReplyCode.ok : ReplyCode.readOnlyFallback, backendKind: backend)
            }
            if !job.process.isRunning {
                let diag = job.diagnostics
                removeDriverJobIfMatching(job, for: device)
                if ntfsBackendFailure(diag) {
                    ntfsBackendCircuit.record(diag)
                }
                return Reply(
                    ok: false,
                    message: L("ntfs.driver.mount_failed", "NTFS mount failed. %@", explainNTFSDriver(diag)),
                    backendKind: backend
                )
            }
            Thread.sleep(forTimeInterval: 0.2)
        }

        let diag = job.diagnostics
        if ntfsBackendFailure(diag) {
            ntfsBackendCircuit.record(diag)
        }
        // A verified new mount may have appeared between the loop and timeout.
        let postSnapshot = mountedFilesystems()
        let postMatching = matchingMount(in: postSnapshot)
        if postSnapshot.isEmpty || tracker.accept(currentMount: postMatching)
            || postSnapshot.contains(where: { $0.path == mount || bsdDeviceFromMountSource($0.source) == volume.id }) {
            return Reply(
                ok: false,
                message: L("ntfs.driver.unconfirmed", "NTFS mount status is not confirmed yet. Refresh the list and do not disconnect the drive."),
                uncertain: true,
                code: ReplyCode.uncertain,
                backendKind: backend
            )
        }
        if job.process.isRunning {
            job.process.terminate()
        }
        for _ in 0..<20 {
            if !job.process.isRunning { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if !job.process.isRunning {
            removeDriverJobIfMatching(job, for: device)
        }
        return Reply(
            ok: false,
            message: L("ntfs.driver.timeout", "macOS did not confirm the NTFS mount. %@", explainNTFSDriver(job.diagnostics)),
            uncertain: job.process.isRunning,
            code: job.process.isRunning ? ReplyCode.uncertain : nil,
            backendKind: backend
        )
    } catch {
        ntfsBackendCircuit.record(error.localizedDescription)
        return Reply(
            ok: false,
            message: L("ntfs.driver.launch_failed", "Failed to launch NTFS driver: %@", error.localizedDescription),
            backendKind: detectedNTFSBackendKind()
        )
    }
}

func validNTFSTarget(_ v: Volume) -> Bool {
    validDevice(v.id)
        && validWholeDisk(v.whole)
        && (v.id == v.whole || v.id.hasPrefix(v.whole + "s"))
        && v.ntfs
        && !isMetadataPartition(v.content)
        && ntfsMountToken(v) != nil
        && !v.internalDisk
        && !v.locked
        && v.mount != "/"
        && !v.mount.hasPrefix("/System/")
}

func explainNTFSDriver(_ text: String) -> String {
    if text.contains("returned 69") || text.contains("4099") || text.contains("not enabled") {
        return L(
            "ntfs.driver.fskit_error",
            "macOS could not start the filesystem extension. Check File System Extensions in System Settings; if already enabled, save your work and restart your Mac.\n%@",
            String(text.suffix(1800))
        )
    }
    return explain(CommandResult(code: 1, text: text))
}

func localizedPreflightReason(exitCode: Int32) -> String? {
    switch exitCode {
    case 20:
        return L(
            "ntfs.preflight.busy",
            "The volume is currently in use or unavailable for verification. Close apps using the drive and try again."
        )
    case 21:
        return L(
            "ntfs.preflight.dirty",
            "Windows marked this NTFS volume for checking. Connect the drive to Windows, run chkdsk, and eject it safely."
        )
    case 22:
        return L(
            "ntfs.preflight.hibernated",
            "Windows is in hibernation on this volume. Start Windows, shut it down completely, and reconnect the drive."
        )
    case 23:
        return L(
            "ntfs.preflight.pending_log",
            "This NTFS volume has unfinished Windows journal changes. Open it in Windows and shut down Windows completely before writing from macOS."
        )
    case 24:
        return L(
            "ntfs.preflight.fast_startup",
            "Windows Fast Startup left this volume locked for writing. Restart Windows or disable Fast Startup, then shut down completely."
        )
    case 28:
        return L(
            "ntfs.preflight.recovery_failed",
            "An earlier journal recovery did not complete cleanly. Write access stays disabled to protect your files; check the drive in Windows."
        )
    default:
        return nil
    }
}

func parsePreflightProgressPercent(_ output: String) -> Int? {
    guard let regex = try? NSRegularExpression(pattern: #"\b([0-9]{1,3})%"#),
          let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
          let range = Range(match.range(at: 1), in: output),
          let value = Int(output[range]),
          (0...100).contains(value) else {
        return nil
    }
    return value
}

func parsePruneUndoOutput(_ output: String) -> (removed: Int, kept: Int)? {
    let pattern = #"Pruned\s+([0-9]+)\s+old\s+undo\s+journal\(s\),\s*kept\s+([0-9]+)"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
          let r1 = Range(match.range(at: 1), in: output),
          let r2 = Range(match.range(at: 2), in: output),
          let removed = Int(output[r1]),
          let kept = Int(output[r2]) else {
        return nil
    }
    return (removed, kept)
}

func localizedPruneUndoSuccessMessage(from output: String) -> String {
    if let counts = parsePruneUndoOutput(output) {
        return L(
            "ntfs.prune_undo.summary",
            "Removed %d old recovery backup(s); kept %d.",
            counts.removed,
            counts.kept
        )
    }
    return L("ntfs.prune_undo.ok", "Old recovery backups removed.")
}

private func registerRunningNTFS(_ volume: Volume, path: String, cacheMode: String) -> Bool {
    guard ntfsUsesLocalBridge else { return true }
    guard let pid = currentDriverPID(for: "/dev/" + volume.id) else { return false }
    return registerLocalNTFS(volume, path: path, guardPID: pid, cacheMode: cacheMode)
}

struct NTFSOperations {
    var command: (String, [String], Double) -> CommandResult = { path, args, timeout in
        if path == "/usr/sbin/diskutil", args.count == 2, args[0] == "unmount", validDevice(args[1]) {
            return unmountWithArbitration(args[1], timeout: timeout)
        }
        return run(path, args, timeout: timeout)
    }
    var start: (Volume, String, uid_t, Bool) -> Reply = {
        startNTFSDriver(volume: $0, mount: $1, uid: $2, readOnly: $3)
    }
    var active: (String) -> Bool = { device in
        let bsd = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
        return isGuardAlive(device: bsd, receipt: localNTFSReceipt(bsd))
    }
    var prepare: (String) -> Bool = { path in
        prepareNTFSMountPoint(path, mounted: mountedFilesystems())
    }
    var wait: () -> Void = { Thread.sleep(forTimeInterval: 0.25) }
    var backendUnavailable: () -> String? = { ntfsUsesLocalBridge ? nil : ntfsBackendCircuit.unavailable }
    var prepareLocal: (String) -> Bool = { path in
        prepareLocalNTFSDirectory(path, usesLocalBridge: ntfsUsesLocalBridge, mounted: mountedFilesystems())
    }
    var register: (Volume, String) -> Bool = { registerRunningNTFS($0, path: $1, cacheMode: "safe") }
    var trustedExecutable: (String) -> Bool = { path in
        getuid() != 0 || isTrustedRootOwnedFile(path: path)
    }
    var resolveDestination: (Volume) -> String? = { volume in
        let mounts = mountedFilesystems()
        guard !mounts.isEmpty else { return nil }
        return resolveNTFSMountDestination(
            for: volume,
            receipts: allLocalNTFSReceipts(),
            mounted: mounts,
            isAlive: { isGuardAlive(device: $0.device, receipt: $0) }
        )
    }
}

func mountNTFS(
    _ volume: Volume,
    uid: uid_t,
    validate: (Volume) -> Volume? = validatedVolume,
    operations ops: NTFSOperations = .init()
) -> Reply {
    guard validNTFSTarget(volume), let current = validate(volume), current.identity == volume.identity,
          let session = UInt64(current.mediaSession), session > 0, String(session) == current.mediaSession,
          validNTFSTarget(current) else {
        return Reply(ok: false, message: L("ntfs.mount.invalid_target", "NTFS: device changed or is not eligible for write access."))
    }
    if current.hasLegacyExport {
        return Reply(ok: false, message: diskPilotConflictMessage, code: ReplyCode.busy)
    }
    if current.mounted && current.accessKnown && !current.readOnly {
        return Reply(ok: true, message: L("ntfs.mount.already_rw", "NTFS volume is already mounted for reading and writing."), code: ReplyCode.ok)
    }
    // Only the original, confirmed native read-only mount can be handed off.
    // A mount appearing while we wait for the device lock belongs to another operation.
    func canRelease(_ v: Volume) -> Bool {
        !v.mounted || (v.mount == volume.mount && v.mount == current.mount && v.accessKnown && v.readOnly
            && v.fs.lowercased() == "ntfs" && v.mount.hasPrefix("/Volumes/")
            && !isValidNTFSMountPath(v.mount, for: v))
    }
    guard current.whole == volume.whole, canRelease(current) else {
        return Reply(ok: false, message: L("ntfs.mount.changed_before_mount", "Drive state changed before mounting NTFS."))
    }
    guard let destination = ops.resolveDestination(current),
          isValidNTFSMountPath(destination, for: current) else {
        return Reply(ok: false, message: L("ntfs.mount.path_busy", "Close files on the previous NTFS mount, refresh, then try again."),
                     retryable: true, code: ReplyCode.busy)
    }

    let device = "/dev/" + current.id

    func refreshed() -> Volume? {
        guard let v = validate(volume), v.identity == current.identity, v.whole == current.whole,
              v.size == current.size, validNTFSTarget(v), !v.hasLegacyExport else { return nil }
        return v
    }

    // A previously free path can become occupied by another clone while
    // preflight, Disk Arbitration or directory preparation is in progress.
    func destinationIsFree(_ v: Volume) -> Bool {
        !ops.active(device) && ops.resolveDestination(v) == destination
    }

    func verifyReadOnly() -> Bool {
        for index in 0..<5 {
            guard let v = refreshed() else { return false }
            if v.mounted { return v.accessKnown && v.readOnly }
            if index < 4 { ops.wait() }
        }
        return false
    }

    func fallback(_ reason: String, allowFUSE: Bool = true, code: String? = nil) -> Reply {
        guard !ops.active(device) else {
            return Reply(
                ok: false,
                message: L("ntfs.mount.driver_running", "%@\nDriver is still running; remount paused.", reason),
                uncertain: true,
                code: ReplyCode.uncertain
            )
        }
        guard let now = refreshed(), destinationIsFree(now) else {
            return Reply(
                ok: false,
                message: L("ntfs.mount.device_changed", "%@\nDevice changed; recovery stopped.", reason)
            )
        }
        if now.mounted {
            return Reply(
                ok: false,
                message: L("ntfs.mount.current_access", "%@\nCurrent access: %@.", reason, now.accessLabel),
                uncertain: !now.accessKnown,
                code: code ?? (!now.accessKnown ? ReplyCode.uncertain : ReplyCode.readOnlyFallback)
            )
        }

        let native = ops.command("/usr/sbin/diskutil", ["mount", "readOnly", now.id], 25)
        if native.timedOut {
            return Reply(ok: false, message: reason + "\n" + explain(native), uncertain: true, code: ReplyCode.uncertain)
        }
        if native.code == 0 {
            if verifyReadOnly() {
                return Reply(
                    ok: false,
                    message: L("ntfs.mount.ro_fallback_ok", "%@\nDrive mounted read-only; you can copy files to your Mac.", reason),
                    code: code ?? ReplyCode.readOnlyFallback
                )
            }
            return Reply(
                ok: false,
                message: L("ntfs.mount.ro_unconfirmed", "%@\nRead-only mode was not confirmed; remount paused.", reason),
                uncertain: true,
                code: ReplyCode.uncertain
            )
        }

        guard allowFUSE,
              ops.backendUnavailable() == nil,
              !ops.active(device),
              let checked = refreshed(), !checked.mounted, destinationIsFree(checked),
              ops.prepare(destination) else {
            return Reply(
                ok: false,
                message: L("ntfs.mount.ro_failed", "%@\nRead-only mount: %@", reason, explain(native)),
                code: code
            )
        }
        guard ops.prepareLocal(destination) else {
            return Reply(
                ok: false,
                message: L("ntfs.mount.prepare_local_failed", "%@\nCould not prepare mount folder.", reason),
                code: code
            )
        }

        guard let final = refreshed(), !final.mounted, destinationIsFree(final) else {
            return Reply(ok: false, message: L("ntfs.mount.changed_before_mount", "Drive state changed before mounting NTFS."))
        }
        let ro = ops.start(final, destination, uid, true)
        if ro.ok && !ops.register(current, destination) {
            return Reply(
                ok: false,
                message: L("ntfs.mount.register_unconfirmed", "Volume mounted, but device binding could not be verified. Do not disconnect the drive."),
                uncertain: true,
                code: ReplyCode.uncertain
            )
        }
        if ro.ok && verifyReadOnly() {
            return Reply(
                ok: false,
                message: L("ntfs.mount.ro_helper_ok", "%@\nNTFS mounted read-only via the helper driver.", reason),
                code: code ?? ReplyCode.readOnlyFallback
            )
        }
        let isUncertain = (ro.uncertain == true) || ops.active(device)
        return Reply(
            ok: false,
            message: L("ntfs.mount.ro_both_failed", "%@\nSystem read-only: %@\nHelper driver: %@", reason, explain(native), ro.message),
            uncertain: isUncertain,
            code: isUncertain ? ReplyCode.uncertain : code
        )
    }

    guard !ops.active(device) else {
        return Reply(
            ok: false,
            message: L("ntfs.mount.request_in_progress", "An NTFS request is still in progress; please refresh the list."),
            uncertain: true,
            code: ReplyCode.uncertain
        )
    }
    if let unavailable = ops.backendUnavailable() {
        return fallback(unavailable, allowFUSE: false, code: ReplyCode.unsupported)
    }
    guard ops.prepare(destination) else {
        return fallback(L("ntfs.mount.path_busy", "NTFS mount path is occupied; nothing was overwritten."), allowFUSE: false)
    }

    let preflightPath = resolvedHelperDirectory + "/bin/ntfs-preflight"
    guard ops.trustedExecutable(preflightPath) else {
        return fallback(
            L("format.helper.preflight_missing", "ntfs-preflight binary is missing or invalid in the privileged helper directory."),
            allowFUSE: false,
            code: ReplyCode.unsupported
        )
    }

    guard let eligible = refreshed(), canRelease(eligible), destinationIsFree(eligible) else {
        return Reply(ok: false, message: L("ntfs.mount.changed_before_mount", "Drive state changed before mounting NTFS."))
    }
    let preflight = ops.command(preflightPath, [device], 15)
    if preflight.timedOut {
        return Reply(ok: false, message: explain(preflight), uncertain: true, code: ReplyCode.uncertain)
    }
    if ntfsPermissionDenied(preflight) {
        permissionDeniedLock.lock()
        permissionDeniedVolume = current
        permissionDeniedLock.unlock()
        var reply = fallback(ntfsPermissionMessage, allowFUSE: false, code: ReplyCode.permissionRequired)
        reply.permissionRequired = true
        reply.code = ReplyCode.permissionRequired
        return reply
    }
    if preflight.code == 27 {
        // Journal clearing continues in bounded rounds: return journalProgress directly
        // WITHOUT mounting/unmounting read-only in between rounds.
        let msg: String
        if let percent = parsePreflightProgressPercent(preflight.text) {
            msg = L("ntfs.journal.progress_detail", "NTFS journal cleanup is in progress. %@", "\(percent)%")
        } else {
            msg = L("ntfs.journal.progress", "NTFS journal cleanup is in progress. Continuing automatically…")
        }
        return Reply(ok: false, message: msg, code: ReplyCode.journalProgress)
    }
    guard preflight.code == 0 else {
        let isMetaBusy = preflight.text.contains("Cannot read NTFS metadata: Resource busy")
        if isMetaBusy, current.mounted || validate(volume)?.mounted == true {
            // Keep the handoff marker expected by NTFSHandoff.swift for mounted read-only NTFS handoff.
            return fallback(
                L("ntfs.mount.preflight_blocked", "NTFS write blocked by safety preflight. %@", "Cannot read NTFS metadata: Resource busy"),
                code: ReplyCode.busy
            )
        }
        if let localizedReason = localizedPreflightReason(exitCode: preflight.code) {
            return fallback(
                L("ntfs.mount.preflight_blocked", "NTFS write blocked by safety preflight. %@", localizedReason),
                code: (preflight.code == 20 || isMetaBusy) ? ReplyCode.busy : nil
            )
        }
        return fallback(
            L("ntfs.mount.preflight_blocked", "NTFS write blocked by safety preflight. %@", explain(preflight)),
            code: isMetaBusy ? ReplyCode.busy : nil
        )
    }

    permissionDeniedLock.lock()
    if permissionDeniedVolume?.identity == current.identity {
        permissionDeniedVolume = nil
    }
    permissionDeniedLock.unlock()

    guard let checked = refreshed(), canRelease(checked), destinationIsFree(checked) else {
        return Reply(ok: false, message: L("ntfs.mount.changed_during_check", "Drive changed during NTFS safety check."))
    }
    if checked.mounted {
        let unmount = ops.command("/usr/sbin/diskutil", ["unmount", checked.id], 30)
        guard unmount.code == 0 && !unmount.timedOut else {
            return Reply(
                ok: false,
                message: explain(unmount),
                retryable: busyResult(unmount),
                uncertain: unmount.timedOut,
                code: unmount.timedOut ? ReplyCode.uncertain : (busyResult(unmount) ? ReplyCode.busy : nil)
            )
        }
        guard let detached = refreshed(), !detached.mounted, destinationIsFree(detached) else {
            return Reply(ok: false, message: L("ntfs.mount.changed_before_mount", "Drive state changed before mounting NTFS."))
        }
    }
    guard ops.prepareLocal(destination) else {
        return fallback(L("ntfs.mount.prepare_failed", "Could not prepare the NTFS mount folder."), allowFUSE: false)
    }

    guard let final = refreshed(), !final.mounted, destinationIsFree(final) else {
        return Reply(ok: false, message: L("ntfs.mount.changed_before_mount", "Drive state changed before mounting NTFS."))
    }
    let result = ops.start(final, destination, uid, false)
    if (result.ok || result.code == ReplyCode.readOnlyFallback) && !ops.register(current, destination) {
        return Reply(
            ok: false,
            message: L("ntfs.mount.register_unconfirmed", "Volume mounted, but device binding could not be verified. Do not disconnect the drive."),
            uncertain: true,
            code: ReplyCode.uncertain
        )
    }
    if result.ok || result.code == ReplyCode.readOnlyFallback || result.uncertain == true {
        return result
    }
    return fallback(result.message)
}

private func handleFormatInHelper(_ request: Request) -> Reply {
    guard validWholeDisk(request.device),
          let rawLabel = request.formatLabel,
          let rawScheme = request.formatScheme,
          let expectedSize = request.formatSize,
          expectedSize > 0,
          let expectedSession = request.formatSession,
          !expectedSession.isEmpty else {
        return Reply(
            ok: false,
            message: L("format.helper.invalid_args", "Invalid NTFS format parameters."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported
        )
    }

    let labelCheck = validateDiskLabel(rawLabel, format: .ntfs)
    guard labelCheck.ok else {
        return Reply(
            ok: false,
            message: labelCheck.error ?? L("format.error.invalid_label", "Invalid volume name."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported
        )
    }

    let scheme: PartitionScheme
    switch rawScheme {
    case "GPT":
        scheme = .gpt
    case "MBRFormat":
        scheme = .mbr
    default:
        return Reply(
            ok: false,
            message: L("format.helper.invalid_args", "Invalid NTFS format parameters."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported
        )
    }

    guard allowedSchemes(for: .ntfs, diskSize: expectedSize).contains(scheme) else {
        return Reply(
            ok: false,
            message: L("format.error.scheme_unsupported", "Partition scheme %@ is not supported for the selected format or disk size.", scheme.title),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported
        )
    }

    let whole = request.device
    let expectedMediaName = request.formatMediaName ?? ""

    func verifyExternalPhysicalWhole(requireReadWriteOpen: Bool) -> Reply? {
        guard let target = resolveFormatTarget(whole: whole),
              validFormatTarget(target) == nil,
              target.mediaSession == expectedSession,
              target.totalSize == expectedSize,
              target.mediaName == expectedMediaName else {
            return Reply(
                ok: false,
                message: L("format.helper.verify_failed", "Physical drive verification failed before NTFS formatting."),
                protocolVersion: ntfsProtocolVersion,
                code: ReplyCode.unsupported
            )
        }
        let flags: Int32 = (requireReadWriteOpen ? O_RDWR : O_RDONLY) | O_NONBLOCK | O_CLOEXEC
        let fd = Darwin.open("/dev/" + whole, flags)
        if fd >= 0 {
            close(fd)
            return nil
        }
        let err = errno
        if err == EPERM || err == EACCES {
            return Reply(
                ok: false,
                message: "MOUNTBRIDGE_FORMAT_HELPER_FDA_REQUIRED: " + ntfsPermissionMessage,
                protocolVersion: ntfsProtocolVersion,
                permissionRequired: true,
                code: ReplyCode.permissionRequired
            )
        }
        if !requireReadWriteOpen && err == EBUSY {
            return nil
        }
        return Reply(
            ok: false,
            message: NSError(domain: NSPOSIXErrorDomain, code: Int(err)).localizedDescription,
            protocolVersion: ntfsProtocolVersion,
            code: err == EBUSY ? ReplyCode.busy : ReplyCode.unsupported
        )
    }

    let helperDir = resolvedHelperDirectory
    let mkntfsPath = helperDir + "/bin/mkntfs"
    let preflightPath = helperDir + "/bin/ntfs-preflight"
    guard isTrustedRootOwnedFile(path: mkntfsPath) else {
        return Reply(
            ok: false,
            message: L("format.helper.mkntfs_missing", "mkntfs binary is missing or invalid in the privileged helper directory."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported
        )
    }
    guard isTrustedRootOwnedFile(path: preflightPath) else {
        return Reply(
            ok: false,
            message: L("format.helper.preflight_missing", "ntfs-preflight binary is missing or invalid in the privileged helper directory."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported
        )
    }

    // Fail closed on device verification before unmounting or touching disk.
    if let errReply = verifyExternalPhysicalWhole(requireReadWriteOpen: false) {
        return errReply
    }

    // Cleanly unmount any MountBridge-managed local NTFS mounts on this physical disk.
    let invBefore = Inventory.read(timeout: 15)
    for sibling in invBefore.volumes where sibling.whole == whole {
        if let receipt = localNTFSReceipt(sibling.id), receipt.identity == sibling.identity {
            let unmountReply = unmountLocalNTFS(sibling)
            if !unmountReply.ok {
                return unmountReply
            }
        }
    }

    // Unmount any synthesized APFS container backed by this physical whole disk so
    // APFS -> NTFS formatting releases mounted APFS volumes cleanly before eraseDisk.
    if let allDisks = plist(["list", "-plist"], timeout: 15),
       let allTrees = allDisks["AllDisksAndPartitions"] as? [[String: Any]] {
        let protected = startupPhysicalDevices(allTrees)
        for tree in allTrees {
            guard let containerID = tree["DeviceIdentifier"] as? String,
                  validWholeDisk(containerID),
                  containerID != whole,
                  !protected.contains(containerID) else {
                continue
            }
            let stores = tree["APFSPhysicalStores"] as? [[String: Any]] ?? []
            let backedByWhole = stores.contains { store in
                let dev = store["DeviceIdentifier"] as? String ?? ""
                return dev == whole || dev.hasPrefix(whole + "s")
            }
            if backedByWhole {
                let unmountContainer = run("/usr/sbin/diskutil", ["unmountDisk", "/dev/" + containerID], timeout: 30)
                guard unmountContainer.code == 0 && !unmountContainer.timedOut else {
                    return Reply(
                        ok: false,
                        message: explain(unmountContainer),
                        protocolVersion: ntfsProtocolVersion,
                        retryable: busyResult(unmountContainer),
                        uncertain: unmountContainer.timedOut,
                        code: unmountContainer.timedOut ? ReplyCode.uncertain : (busyResult(unmountContainer) ? ReplyCode.busy : nil)
                    )
                }
            }
        }
    }

    // Built-in verified NTFS formatter running directly inside root MountBridgeHelper.
    // (Never invokes format-disk.sh subprocess.)
    let unmountDisk = run("/usr/sbin/diskutil", ["unmountDisk", "/dev/" + whole], timeout: 30)
    guard unmountDisk.code == 0 && !unmountDisk.timedOut else {
        return Reply(
            ok: false,
            message: explain(unmountDisk),
            protocolVersion: ntfsProtocolVersion,
            retryable: busyResult(unmountDisk),
            uncertain: unmountDisk.timedOut,
            code: unmountDisk.timedOut ? ReplyCode.uncertain : (busyResult(unmountDisk) ? ReplyCode.busy : nil)
        )
    }

    // Before diskutil eraseDisk, allow O_RDONLY (tolerating EBUSY from an idle synthesized
    // APFS container backing store) while still catching FDA EPERM/EACCES + identity/session swap.
    // Strict O_RDWR verification runs after eraseDisk + staging unmount and immediately before mkntfs.
    if let errReply = verifyExternalPhysicalWhole(requireReadWriteOpen: false) {
        return errReply
    }

    let erase = run("/usr/sbin/diskutil", ["eraseDisk", "ExFAT", "NTFSData", scheme.diskutilArg, "/dev/" + whole], timeout: 120)
    guard erase.code == 0 && !erase.timedOut else {
        return Reply(
            ok: false,
            message: explain(erase),
            protocolVersion: ntfsProtocolVersion,
            uncertain: erase.timedOut,
            code: erase.timedOut ? ReplyCode.uncertain : nil
        )
    }

    var unmountedStaged = false
    for _ in 0..<8 {
        if run("/usr/sbin/diskutil", ["unmountDisk", "/dev/" + whole], timeout: 15).code == 0 {
            unmountedStaged = true
            break
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
    guard unmountedStaged else {
        return Reply(
            ok: false,
            message: L("format.helper.partition_failed", "Could not verify the single data partition after erasing the disk."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.busy
        )
    }

    // Inspect the newly created single data partition.
    guard let listDict = plist(["list", "-plist", "/dev/" + whole], timeout: 15),
          let trees = listDict["AllDisksAndPartitions"] as? [[String: Any]] else {
        return Reply(
            ok: false,
            message: L("format.helper.partition_failed", "Could not verify the single data partition after erasing the disk."),
            protocolVersion: ntfsProtocolVersion
        )
    }

    var dataParts: [String] = []
    for tree in trees where tree["DeviceIdentifier"] as? String == whole {
        for part in tree["Partitions"] as? [[String: Any]] ?? [] {
            let cid = part["DeviceIdentifier"] as? String ?? ""
            let content = part["Content"] as? String ?? ""
            if ["EFI", "Apple_Boot", "Microsoft Reserved"].contains(content)
                || content.contains("Recovery")
                || content.contains("Reserved") {
                continue
            }
            if cid.hasPrefix(whole + "s"), validDevice(cid) {
                dataParts.append(cid)
            }
        }
    }

    guard dataParts.count == 1,
          let part = dataParts.first,
          let partInfo = plist(["info", "-plist", "/dev/" + part], timeout: 15),
          partInfo["ParentWholeDisk"] as? String == whole,
          partInfo["Internal"] as? Bool == false,
          partInfo["OSInternal"] as? Bool != true,
          partInfo["OSInternalMedia"] as? Bool != true else {
        return Reply(
            ok: false,
            message: L("format.helper.partition_failed", "Could not verify the single data partition after erasing the disk."),
            protocolVersion: ntfsProtocolVersion
        )
    }

    if let vop = partInfo["VirtualOrPhysical"] as? String, vop != "Physical" {
        return Reply(
            ok: false,
            message: L("format.helper.verify_failed", "Physical drive verification failed before NTFS formatting."),
            protocolVersion: ntfsProtocolVersion
        )
    }

    let blockSize = (partInfo["DeviceBlockSize"] as? NSNumber)?.int64Value ?? 512
    let offset = (partInfo["PartitionMapPartitionOffset"] as? NSNumber)?.int64Value ?? 0
    guard (blockSize == 512 || blockSize == 4096), offset >= 0, offset % blockSize == 0 else {
        return Reply(
            ok: false,
            message: L("format.helper.partition_failed", "Could not verify the single data partition after erasing the disk."),
            protocolVersion: ntfsProtocolVersion
        )
    }

    // TOCTOU re-verification immediately before mkntfs.
    if let errReply = verifyExternalPhysicalWhole(requireReadWriteOpen: true) {
        return errReply
    }

    let startSector = offset / blockSize
    let mkntfsResult = run(
        mkntfsPath,
        [
            "-Q", "-U",
            "-L", labelCheck.sanitized,
            "-s", String(blockSize),
            "-p", String(startSector),
            "-H", "255",
            "-S", "63",
            "/dev/" + part,
        ],
        timeout: 180
    )
    guard mkntfsResult.code == 0 && !mkntfsResult.timedOut else {
        return Reply(
            ok: false,
            message: explain(mkntfsResult),
            protocolVersion: ntfsProtocolVersion,
            uncertain: mkntfsResult.timedOut,
            code: mkntfsResult.timedOut ? ReplyCode.uncertain : nil
        )
    }

    var preflightOK = false
    var lastPreflight = CommandResult(code: 1, text: "")
    for attempt in 1...3 {
        lastPreflight = run(preflightPath, ["--check-only", "/dev/" + part], timeout: 30)
        if lastPreflight.code == 0 && !lastPreflight.timedOut {
            preflightOK = true
            break
        }
        if lastPreflight.code == 20 && attempt < 3 {
            _ = run("/usr/sbin/diskutil", ["unmount", "/dev/" + part], timeout: 15)
            Thread.sleep(forTimeInterval: 0.5)
            continue
        }
        break
    }
    guard preflightOK else {
        let reason = localizedPreflightReason(exitCode: lastPreflight.code) ?? explain(lastPreflight)
        return Reply(
            ok: false,
            message: reason,
            protocolVersion: ntfsProtocolVersion
        )
    }

    // Silently refresh Disk Arbitration metadata without flashing Finder.
    if run("/usr/sbin/diskutil", ["mount", "readOnly", "nobrowse", "/dev/" + part], timeout: 15).code == 0 {
        _ = run("/usr/sbin/diskutil", ["unmount", "/dev/" + part], timeout: 15)
    }

    return Reply(
        ok: true,
        message: "MOUNTBRIDGE_FORMAT_OK part=\(part) scheme=\(scheme.diskutilArg) label=\(labelCheck.sanitized)\n",
        protocolVersion: ntfsProtocolVersion,
        code: ReplyCode.ok
    )
}

func fskitExtensionBundleIdentifiers(helperBundleID: String? = Bundle.main.bundleIdentifier) -> Set<String> {
    var identifiers: Set<String> = [
        "io.github.mountbridge.fskit.ntfs",
        "local.mountbridge.fskit.ntfs",
    ]
    if let appID = derivedAppBundleIdentifier(from: helperBundleID), appID.hasSuffix(".app") {
        let prefix = String(appID.dropLast(4))
        if !prefix.isEmpty {
            identifiers.insert(prefix + ".fskit.ntfs")
        }
    }
    return identifiers
}

func isFSKitExtensionEnabledInPluginkitOutput(
    _ output: String,
    bundleIdentifiers: Set<String> = fskitExtensionBundleIdentifiers()
) -> Bool {
    for line in output.components(separatedBy: .newlines) {
        guard line.hasPrefix("+") else { continue }
        let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { continue }
        let token = rest.split(whereSeparator: { $0 == "(" || $0.isWhitespace }).first.map(String.init) ?? ""
        if bundleIdentifiers.contains(token) {
            return true
        }
    }
    return false
}

func isFSKitExtensionEnabled(
    bundleIdentifiers: Set<String> = fskitExtensionBundleIdentifiers()
) -> Bool {
    let result = run("/usr/bin/pluginkit", ["-m", "-p", "com.apple.fskit.fsmodule"], timeout: 5)
    guard result.code == 0, !result.timedOut else { return false }
    return isFSKitExtensionEnabledInPluginkitOutput(result.text, bundleIdentifiers: bundleIdentifiers)
}

/// Direct root-helper TCC Full Disk Access probe that works even when no NTFS drive is connected.
func probeRootHelperFullDiskAccess() -> Bool {
    let tccDir = "/Library/Application Support/com.apple.TCC"
    if let dir = opendir(tccDir) {
        closedir(dir)
        let tccDB = tccDir + "/TCC.db"
        let fd = Darwin.open(tccDB, O_RDONLY | O_CLOEXEC)
        if fd >= 0 {
            close(fd)
            return true
        }
        let openErr = errno
        if openErr == EPERM || openErr == EACCES {
            return false
        }
        if access(tccDB, R_OK) == 0 {
            return true
        }
        let accessErr = errno
        return accessErr != EPERM && accessErr != EACCES
    }
    let dirErr = errno
    if dirErr == EPERM || dirErr == EACCES {
        return false
    }
    return true
}

func helperHasFullDiskAccess(runningAsRoot: Bool = (getuid() == 0)) -> Bool {
    guard runningAsRoot else { return true }
    return probeRootHelperFullDiskAccess()
}

/// Report driver availability separately from per-volume permissions.
func ntfsStatusReply(
    backend: String = detectedNTFSBackendKind(),
    usesLocalBridge: Bool = ntfsUsesLocalBridge,
    backendUnavailable: String? = ntfsBackendCircuit.unavailable,
    hasPrivateFusetDriver: Bool = isLocalNTFSDriverExecutable(at: resolvedHelperDirectory + "/bin/ntfs-3g-nfs.bin"),
    hasFuseTServer: Bool = (discoverFuseTServer() != nil),
    isDeveloperIDSigned: Bool = AppIdentity.isDeveloperIDSigned,
    fskitEnabled: Bool = isFSKitExtensionEnabled(),
    hasFullDiskAccess: Bool? = nil
) -> Reply {
    if usesLocalBridge {
        return Reply(
            ok: true,
            message: L("ntfs.status.local_ready", "NTFS: local write bridge installed; access is checked per volume."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.ok,
            backendKind: backend
        )
    }
    if let unavailable = backendUnavailable {
        return Reply(
            ok: false,
            message: unavailable,
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported,
            backendKind: backend
        )
    }
    if hasPrivateFusetDriver {
        if !hasFuseTServer {
            return Reply(
                ok: false,
                message: L(
                    "ntfs.status.fuset_missing",
                    "NTFS write driver is not configured. Enable the MountBridge FSKit extension (macOS 15.4 or later) or install FUSE-T."
                ),
                protocolVersion: ntfsProtocolVersion,
                code: ReplyCode.fusetMissing,
                backendKind: backend
            )
        }
        return Reply(
            ok: false,
            message: L("ntfs.status.missing_components", "NTFS write components are missing."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported,
            backendKind: backend
        )
    }
    if backend == NTFSBackendKind.fskit && isDeveloperIDSigned {
        if fskitEnabled {
            if !(hasFullDiskAccess ?? helperHasFullDiskAccess()) {
                return Reply(
                    ok: false,
                    message: ntfsPermissionMessage,
                    protocolVersion: ntfsProtocolVersion,
                    permissionRequired: true,
                    code: ReplyCode.permissionRequired,
                    backendKind: backend
                )
            }
            return Reply(
                ok: true,
                message: L("ui.status.ntfs_ready_fskit", "NTFS: Ready · FSKit Module"),
                protocolVersion: ntfsProtocolVersion,
                code: ReplyCode.ok,
                backendKind: backend
            )
        }
        return Reply(
            ok: false,
            message: L(
                "ntfs.status.fskit_ready",
                "NTFS: MountBridge FSKit extension is installed; enable it in System Settings → General → Login Items & Extensions → File System Extensions."
            ),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported,
            backendKind: backend
        )
    }
    return Reply(
        ok: false,
        message: L(
            "ntfs.status.oss_ro_only",
            "NTFS is read-only. Update the NTFS service in the setup wizard to install the built-in write driver."
        ),
        protocolVersion: ntfsProtocolVersion,
        code: ReplyCode.unsupported,
        backendKind: backend
    )
}

/// The installer creates its directory before checking for an exclusive
/// operations.lock. Acquire shared access first, then check that directory:
/// either setup observes the running request, or this request observes setup.
func withNTFSOperationLock(
    _ action: String,
    directory: String = "/var/run/local.mountbridge",
    installer: String = "/var/run/local.mountbridge.install.lock",
    owner: uid_t = 0,
    perform: () -> Reply
) -> Reply {
    if action == "status" || action == "blockers" { return perform() }
    func blocked() -> Reply {
        Reply(ok: false, message: L("ntfs.service.busy", "NTFS helper is currently performing a disk operation…"),
              protocolVersion: ntfsProtocolVersion, retryable: true, code: ReplyCode.busy)
    }
    let dir = Darwin.open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { return blocked() }
    defer { close(dir) }
    var st = stat()
    guard fstat(dir, &st) == 0, st.st_uid == owner,
          (st.st_mode & S_IFMT) == S_IFDIR, (st.st_mode & 0o022) == 0 else { return blocked() }
    let fd = openat(dir, "operations.lock", O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return blocked() }
    defer { close(fd) }
    guard fstat(fd, &st) == 0, st.st_uid == owner, st.st_nlink == 1,
          (st.st_mode & S_IFMT) == S_IFREG, [0o600, 0o644].contains(st.st_mode & 0o7777),
          flock(fd, LOCK_SH | LOCK_NB) == 0,
          lstat(installer, &st) != 0, errno == ENOENT else { return blocked() }
    return perform()
}

func handle(_ request: Request, _ uid: uid_t, isDeveloperIDSigned: Bool = false) -> Reply {
    handle(request, VerifiedPeer(uid: uid, isDeveloperIDSigned: isDeveloperIDSigned))
}

func handle(_ request: Request, _ peer: VerifiedPeer) -> Reply {
    L10n.withLanguageCode(request.language) {
        handleLocalized(request, peer)
    }
}

private func handleLocalized(_ request: Request, _ peer: VerifiedPeer) -> Reply {
    if request.action == "status" {
        permissionDeniedLock.lock()
        let denied = permissionDeniedVolume
        permissionDeniedLock.unlock()

        if let denied {
            if let current = sameVolume(denied), validNTFSTarget(current) {
                var accessConfirmed = false
                var accessDenied = false
                let fd = Darwin.open("/dev/" + current.id, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                if fd >= 0 {
                    close(fd)
                    accessConfirmed = true
                } else {
                    let err = errno
                    if err == EPERM || err == EACCES {
                        accessDenied = true
                    } else if err == EBUSY {
                        // A read-only macOS mount holds the partition busy after fallback.
                        // Probe the parent whole-disk node and TCC database so EBUSY never
                        // falsely clears an active Full Disk Access denial.
                        let wholeFD = Darwin.open("/dev/" + current.whole, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                        if wholeFD >= 0 {
                            close(wholeFD)
                            accessConfirmed = true
                        } else {
                            let wholeErr = errno
                            if wholeErr == EPERM || wholeErr == EACCES {
                                accessDenied = true
                            } else if helperHasFullDiskAccess() {
                                accessConfirmed = true
                            } else {
                                accessDenied = true
                            }
                        }
                    }
                }
                if accessDenied {
                    return Reply(
                        ok: false,
                        message: ntfsPermissionMessage,
                        protocolVersion: ntfsProtocolVersion,
                        permissionRequired: true,
                        code: ReplyCode.permissionRequired,
                        backendKind: detectedNTFSBackendKind()
                    )
                }
                if accessConfirmed {
                    permissionDeniedLock.lock()
                    permissionDeniedVolume = nil
                    permissionDeniedLock.unlock()
                }
            } else {
                permissionDeniedLock.lock()
                permissionDeniedVolume = nil
                permissionDeniedLock.unlock()
            }
        }

        // Local NFS checks actual media access in preflight. Readability of
        // an unrelated privacy database is not a reliable volume capability.
        // The denial path above remains authoritative for a blocked device.
        return ntfsStatusReply()
    }

    if request.action == "pruneUndo" {
        let preflightPath = resolvedHelperDirectory + "/bin/ntfs-preflight"
        guard isTrustedRootOwnedFile(path: preflightPath) else {
            return Reply(
                ok: false,
                message: L("format.helper.preflight_missing", "ntfs-preflight binary is missing or invalid in the privileged helper directory."),
                protocolVersion: ntfsProtocolVersion,
                code: ReplyCode.unsupported
            )
        }
        let result = run(preflightPath, ["--prune-undo"], timeout: 30)
        return Reply(
            ok: result.code == 0 && !result.timedOut,
            message: result.code == 0
                ? localizedPruneUndoSuccessMessage(from: result.text)
                : explain(result),
            protocolVersion: ntfsProtocolVersion,
            uncertain: result.timedOut,
            code: result.code == 0 ? ReplyCode.ok : (result.timedOut ? ReplyCode.uncertain : ReplyCode.unsupported)
        )
    }

    if request.action == "format" {
        if !peer.isDeveloperIDSigned {
            guard let token = request.formatAuthToken else {
                return Reply(
                    ok: false,
                    message: L(
                        "format.helper.devid_required",
                        "Administrator authorization is required to format a drive as NTFS."
                    ),
                    protocolVersion: ntfsProtocolVersion,
                    notStarted: true,
                    code: ReplyCode.notStarted
                )
            }
            guard consumeFormatAuthorizationTicket(token: token, request: request, peerUID: peer.uid) else {
                return Reply(
                    ok: false,
                    message: L(
                        "format.helper.auth_invalid",
                        "Administrator authorization expired or did not match the selected drive. Please try again."
                    ),
                    protocolVersion: ntfsProtocolVersion,
                    code: ReplyCode.permissionRequired
                )
            }
        }
        guard validWholeDisk(request.device) else {
            return Reply(
                ok: false,
                message: L("format.helper.invalid_args", "Invalid NTFS format parameters."),
                protocolVersion: ntfsProtocolVersion,
                code: ReplyCode.unsupported
            )
        }
        return helperDeviceLocks.withLock(for: request.device) {
            handleFormatInHelper(request)
        }
    }

    if request.action == "blockers" {
        guard validWholeDisk(request.device) || validDevice(request.device) else {
            return Reply(
                ok: false,
                message: L("ntfs.handle.invalid_action", "Unsupported or invalid NTFS helper command."),
                protocolVersion: ntfsProtocolVersion,
                code: ReplyCode.unsupported
            )
        }
        let whole = wholeDiskKey(for: request.device)
        let inventory = Inventory.read(timeout: 5)
        guard inventory.error == nil,
              inventory.wholes.contains(whole),
              let disk = diskDescription(whole),
              disk["Internal"] as? Bool == false,
              disk["VirtualOrPhysical"] as? String == "Physical" else {
            return Reply(
                ok: false,
                message: L("ntfs.handle.not_external", "NTFS: selected volume is not an eligible external physical drive."),
                protocolVersion: ntfsProtocolVersion,
                code: ReplyCode.unsupported
            )
        }
        let mounted = mountedFilesystems()
        let siblings = inventory.volumes.filter { $0.whole == whole }
        let directMounts = mounted.filter { record in
            if let bsd = bsdDeviceFromMountSource(record.source) {
                if bsd == whole || bsd.hasPrefix(whole + "s") || siblings.contains(where: { $0.id == bsd }) {
                    return true
                }
            }
            return record.source == "/dev/" + whole
                || record.source.hasPrefix("/dev/" + whole + "s")
                || siblings.contains(where: { "/dev/" + $0.id == record.source })
        }.map(\.path)
        let mounts = Array(Set(
            siblings.filter(\.mounted).map(\.mount)
                + directMounts
                + (inventory.mountsByWhole[whole] ?? [])
        ).filter(isSafeVolumeMountPath).sorted().prefix(8))
        let found = scanBlockingProcesses(mounts: mounts)
        return Reply(
            ok: true,
            message: "",
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.ok,
            blockers: found
        )
    }

    guard ["mount", "unmount"].contains(request.action), validDevice(request.device) else {
        return Reply(
            ok: false,
            message: L("ntfs.handle.invalid_action", "Unsupported or invalid NTFS helper command."),
            protocolVersion: ntfsProtocolVersion,
            code: ReplyCode.unsupported
        )
    }

    let lockKey = wholeDiskKey(for: request.device)
    return helperDeviceLocks.withLock(for: lockKey) {
        let inventory = Inventory.read(timeout: 5)
        guard inventory.error == nil,
              let volume = inventory.volumes.first(where: { $0.id == request.device && $0.identity == request.identity }),
              validNTFSTarget(volume),
              let whole = diskDescription(volume.whole),
              whole["Internal"] as? Bool == false,
              whole["VirtualOrPhysical"] as? String == "Physical" else {
            return Reply(
                ok: false,
                message: L("ntfs.handle.not_external", "NTFS: selected volume is not an eligible external physical drive."),
                protocolVersion: ntfsProtocolVersion
            )
        }

        if request.action == "unmount" {
            return unmountLocalNTFS(volume, timeoutSeconds: request.unmountTimeout)
        }
        if whole["WritableMedia"] as? Bool != true {
            var roReply = mountNative(volume, readOnly: true)
            if roReply.ok { roReply.code = ReplyCode.readOnlyFallback }
            return roReply
        }

        // Refuse unsupported builds before touching an already usable macOS mount.
        let capability = ntfsStatusReply()
        guard capability.ok else { return capability }

        let cacheMode = (!hasOpenNTFSBridge() && request.cacheMode == "fast") ? "fast" : "safe"
        var ops = NTFSOperations()
        ops.start = { volume, mount, uid, readOnly in
            startNTFSDriver(volume: volume, mount: mount, uid: uid, readOnly: readOnly, cacheMode: cacheMode)
        }
        ops.register = { registerRunningNTFS($0, path: $1, cacheMode: cacheMode) }
        return mountNTFS(volume, uid: peer.uid, operations: ops)
    }
}

func clampedUnmountTimeout(_ requested: Int?) -> Double {
    guard let requested else { return 60.0 }
    return Double(min(60, max(2, requested)))
}

/// Called only after both the mount and guard are gone. The guard removes
/// its receipt on successful close. A surviving binding is a failed or
/// unconfirmed close, even when the helper has lost the original Process.
func confirmNTFSDrain(
    _ receipt: NTFSLocalMount,
    remaining: NTFSLocalMount?,
    driverExit: Int32?,
    acknowledge: () -> Void
) -> Reply {
    if remaining == receipt { acknowledge() }
    guard remaining == nil, driverExit == nil || driverExit == 0 else {
        return Reply(ok: false,
                     message: L("eject.uncertain.verify", "macOS accepted the request, but safe removal could not be verified. Do not unplug the drive yet."),
                     protocolVersion: ntfsProtocolVersion, uncertain: true, code: ReplyCode.uncertain)
    }
    return Reply(ok: true, message: L("ntfs.unmount.ok", "Local NTFS volume unmounted."),
                 protocolVersion: ntfsProtocolVersion, code: ReplyCode.ok)
}

func unmountLocalNTFS(_ volume: Volume, timeoutSeconds: Int? = nil) -> Reply {
    guard let receipt = localNTFSReceipt(volume.id), receipt.identity == volume.identity,
          isValidNTFSMountPath(receipt.path, for: volume) else {
        return Reply(
            ok: false,
            message: L("ntfs.unmount.no_receipt", "Could not verify local NTFS mount binding for this drive."),
            protocolVersion: ntfsProtocolVersion
        )
    }

    // Keep the Process until its exit status has been inspected. Its normal
    // termination callback removes it from driverJobs as soon as it exits.
    let driver = activeDriverJob(for: "/dev/" + volume.id)
    let totalBudget = clampedUnmountTimeout(timeoutSeconds)
    let deadline = ProcessInfo.processInfo.systemUptime + totalBudget
    let umountTimeout: Double = timeoutSeconds == nil
        ? 25.0
        : min(25.0, max(1.0, totalBudget * 0.6))

    let mounts = mountedFilesystems()
    guard !mounts.isEmpty else {
        return Reply(ok: false, message: L("eject.unavailable", "Could not verify drive status. Ejection stopped; do not unplug the cable yet."),
                     protocolVersion: ntfsProtocolVersion, uncertain: true, code: ReplyCode.uncertain)
    }
    let matches = mounts.filter { $0.path == receipt.path }
    if let record = matches.first {
        guard matches.count == 1, localNTFSRecord(record, path: receipt.path) && record.source == receipt.source else {
            return Reply(
                ok: false,
                message: L("ntfs.unmount.other_volume", "Another volume was detected at the mount point."),
                protocolVersion: ntfsProtocolVersion
            )
        }
        let result = run("/sbin/umount", [receipt.path], timeout: umountTimeout)
        guard result.code == 0 && !result.timedOut else {
            return Reply(
                ok: false,
                message: explain(result),
                protocolVersion: ntfsProtocolVersion,
                retryable: busyResult(result),
                uncertain: result.timedOut,
                code: result.timedOut ? ReplyCode.uncertain : (busyResult(result) ? ReplyCode.busy : nil)
            )
        }
    }

    // Wait within our bounded budget (default up to 35s after umount, or remaining sleep window
    // when unmountTimeout is set) for mb-guard + mbcache write-back drain and full unmount,
    // even across MountBridgeHelper restarts via flock + PID start-time verification.
    let drainDeadline = timeoutSeconds == nil
        ? min(deadline, ProcessInfo.processInfo.systemUptime + 35.0)
        : deadline
    while true {
        let guardAlive = isGuardAlive(device: volume.id, receipt: receipt)
        let snapshot = mountedFilesystems()
        if !guardAlive, !snapshot.isEmpty, !snapshot.contains(where: { $0.path == receipt.path }),
           driver?.process.isRunning != true {
            let remaining = localNTFSReceipt(volume.id)
            let result = confirmNTFSDrain(receipt, remaining: remaining, driverExit: driver?.process.terminationStatus) {
                // Acknowledge an unconfirmed close only once, under the helper's
                // per-device lock. Never delete a replacement attachment's receipt.
                _ = Darwin.unlink("/var/run/local.mountbridge/mount-\(volume.id).json")
            }
            if remaining == nil || remaining == receipt { _ = rmdir(receipt.path) }
            return result
        }
        let remaining = drainDeadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 {
            break
        }
        Thread.sleep(forTimeInterval: min(0.2, remaining))
    }

    return Reply(
        ok: false,
        message: L("ntfs.unmount.draining", "NTFS driver is still finishing write-back. Do not disconnect the drive yet."),
        protocolVersion: ntfsProtocolVersion,
        uncertain: true,
        code: ReplyCode.driverDraining
    )
}
