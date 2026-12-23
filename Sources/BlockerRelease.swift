// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin

func blockerPIDs(_ output: String) -> Set<pid_t> {
    blockerPIDsFromFieldOutput(output)
}

func executableOnVolume(_ executable: String, mounts: [String]) -> Bool {
    mounts.contains { isSafeVolumeMountPath($0) && executable.hasPrefix($0 + "/") }
}

private func runningApplication(for pid: Int32) -> NSRunningApplication? {
    NSRunningApplication(processIdentifier: pid)
}

private func sanitizeAppDisplayName(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw
        .prefix(100)
        .filter { !$0.isNewline && !$0.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) }
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("\\") else { return nil }
    return trimmed
}

/// Enriches raw POSIX/helper blocker records with macOS AppKit application names,
/// bundle identifiers, activation policies, and user-configured protected apps.
func enrichBlockingProcesses(
    _ raw: [BlockingProcess],
    protectedBundleIDs: Set<String>
) -> [BlockingProcess] {
    let mergedProtected = protectedBundleIDs.union(BlockerProtection.defaultBundleIDs)
    var enriched: [BlockingProcess] = []
    enriched.reserveCapacity(raw.count)

    for var proc in raw {
        let app = runningApplication(for: proc.pid)
        let bundleID = app?.bundleIdentifier
        proc.bundleID = bundleID
        if let localized = sanitizeAppDisplayName(app?.localizedName) {
            proc.name = localized
        }
        let execPath = processExecutablePath(pid: proc.pid)
        if isSpotlightSystemDaemonName(proc.name) || proc.uid == 0 {
            proc.category = .systemDaemon
        } else if isImmutableProtectedBlocker(
            pid: proc.pid,
            name: proc.name,
            bundleID: bundleID,
            executablePath: execPath
        ) || shouldProtectBlocker(bundleID: bundleID, protectedBundleIDs: mergedProtected) {
            proc.category = .protected
        } else if let app, app.activationPolicy == .regular {
            proc.category = .regularApp
        } else if !proc.isWriting && isStatelessPreviewHelperName(proc.name, executablePath: execPath) {
            proc.category = .systemHelper
        } else {
            proc.category = .background
        }
        enriched.append(proc)
    }

    return sortBlockingProcesses(enriched)
}

/// Queries the privileged helper (`action: "blockers"`, read-only, no file paths) when available
/// to see both user processes and root daemons (`mds_stores`, `mdworker*`), merging with local
/// non-blocking `lsof -b` and AppKit metadata.
func inspectLiveBlockers(
    whole: String,
    mounts: [String],
    failure: CommandResult,
    helperReady: Bool,
    protectedBundleIDs: Set<String>
) -> [BlockingProcess] {
    var byPID: [Int32: BlockingProcess] = [:]

    if helperReady && validWholeDisk(whole) {
        let reply = helperCall(Request(action: "blockers", device: whole, identity: ""), timeout: 4)
        if reply.ok, let rootBlockers = reply.blockers {
            for proc in rootBlockers {
                byPID[proc.pid] = proc
            }
        }
    }

    let localBlockers = scanBlockingProcesses(mounts: mounts, fallbackFailure: failure)
    for proc in localBlockers {
        if var existing = byPID[proc.pid] {
            existing.isWriting = existing.isWriting || proc.isWriting
            existing.isCWDOnly = existing.isCWDOnly && proc.isCWDOnly
            existing.executableOnDisk = existing.executableOnDisk || proc.executableOnDisk
            if existing.startSec == 0 && proc.startSec > 0 {
                existing.startSec = proc.startSec
                existing.startUsec = proc.startUsec
            }
            byPID[proc.pid] = existing
        } else {
            byPID[proc.pid] = proc
        }
    }

    return enrichBlockingProcesses(Array(byPID.values), protectedBundleIDs: protectedBundleIDs)
}

private func appKitBlockerStopHooks() -> BlockerStopHooks {
    var hooks = BlockerStopHooks()
    hooks.bundleIDForPID = { pid in
        runningApplication(for: pid)?.bundleIdentifier
    }
    hooks.isRegularApp = { pid in
        runningApplication(for: pid)?.activationPolicy == .regular
    }
    hooks.gentleStop = { pid in
        if let app = runningApplication(for: pid), app.activationPolicy == .regular {
            if Thread.isMainThread {
                return app.terminate()
            }
            return DispatchQueue.main.sync { app.terminate() }
        }
        return kill(pid, SIGTERM) == 0
    }
    hooks.forceStop = { pid in
        if let app = runningApplication(for: pid), app.activationPolicy == .regular {
            let accepted: Bool
            if Thread.isMainThread {
                accepted = app.forceTerminate()
            } else {
                accepted = DispatchQueue.main.sync { app.forceTerminate() }
            }
            if accepted { return true }
        }
        return kill(pid, SIGKILL) == 0
    }
    return hooks
}

/// Tier-1 automatic zero-data-loss release for stateless preview/thumbnail helpers
/// (`QuickLookUIService`, `qlmanage`, `ThumbnailExtension`) owned by the current console user.
/// Never touches writers, regular apps, Finder, or system daemons.
func releaseStatelessPreviewHelpers(
    _ blockers: [BlockingProcess],
    mounts: [String],
    cancelled: () -> Bool = { false }
) -> Bool {
    let helpers = blockers.filter {
        $0.category == .systemHelper && !$0.isWriting && $0.uid != 0 && $0.uid == getuid()
    }
    guard !helpers.isEmpty, !cancelled() else { return false }
    let report = stopBlockingProcessesCore(
        helpers,
        mounts: mounts,
        force: false,
        protectedBundleIDs: BlockerProtection.defaultBundleIDs,
        gentleWaitLimit: 0.8,
        forceWaitLimit: 0.0,
        cancelled: cancelled,
        hooks: appKitBlockerStopHooks()
    )
    return report.anySignaled
}

/// User-triggered blocker release (gentle `force: false`, or confirmed two-phase `force: true`).
func stopBlockingProcesses(
    _ targets: [BlockingProcess],
    mounts: [String],
    force: Bool,
    protectedBundleIDs: Set<String> = BlockerProtection.configuredBundleIDs(),
    cancelled: () -> Bool = { false }
) -> BlockerStopReport {
    stopBlockingProcessesCore(
        targets,
        mounts: mounts,
        force: force,
        protectedBundleIDs: protectedBundleIDs,
        gentleWaitLimit: force ? 2.5 : 2.0,
        forceWaitLimit: 2.0,
        cancelled: cancelled,
        hooks: appKitBlockerStopHooks()
    )
}

/// Explicit fast path. Signals only verified reader/CWD blockers; the normal
/// EjectEngine retains sole ownership of unmount, NTFS drain and safe removal.
func quicklyStopReadBlockers(
    _ targets: [BlockingProcess],
    mounts: [String],
    protectedBundleIDs: Set<String>,
    canContinue: () -> Bool
) -> BlockerStopReport {
    let paths = Array(Set(mounts)).sorted()
    guard !paths.isEmpty, paths.count <= 8, paths.allSatisfy(isSafeVolumeMountPath) else {
        return BlockerStopReport()
    }
    let records = mountedFilesystems()
    guard paths.allSatisfy({ path in
        guard let entry = records.first(where: { $0.path == path }) else { return false }
        return entry.kind.lowercased() != "nfs" || nfsNotResponding(entry) == false
    }) else { return BlockerStopReport() }

    func sameMounts() -> Bool {
        let live = mountedFilesystems()
        return paths.allSatisfy { path in
            guard let before = records.first(where: { $0.path == path }),
                  let after = live.first(where: { $0.path == path }) else { return false }
            return before.source == after.source && before.kind == after.kind
                && before.fsid0 == after.fsid0 && before.fsid1 == after.fsid1
        }
    }

    var hooks = appKitBlockerStopHooks()
    // Do not hand a stale PID to a delayed AppKit dispatch after the live check.
    hooks.forceStop = { pid in kill(pid, SIGKILL) == 0 }
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    return forceStopVerifiedReaders(
        targets,
        protectedBundleIDs: protectedBundleIDs,
        canContinue: { canContinue() && ProcessInfo.processInfo.systemUptime < deadline && sameMounts() },
        liveReadOnly: { pid in
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            let result = run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-Fpfa", "+f", "--"] + paths, timeout: remaining)
            return hasOnlyReadBlockerHandles(result, pid: pid)
        },
        hooks: hooks
    )
}

/// Enabled explicitly in settings (`closeBlockers`). Sends normal Quit requests to non-protected
/// regular apps and `SIGTERM` to non-protected user background/CLI processes holding the drive
/// (never automatic `SIGKILL`, never touches Finder or protected apps).
final class BlockerReleaser {
    private var requested = Set<String>()
    private let cancelled: () -> Bool
    let protectedBundleIDs: Set<String>

    init(
        protectedBundleIDs: Set<String>? = nil,
        cancelled: @escaping () -> Bool = { false }
    ) {
        self.protectedBundleIDs = (protectedBundleIDs ?? BlockerProtection.configuredBundleIDs())
            .union(BlockerProtection.defaultBundleIDs)
        self.cancelled = cancelled
    }

    func release(_ mounts: [String]) -> String {
        let validMounts = Array(Set(mounts.filter(isSafeVolumeMountPath)).sorted().prefix(8))
        guard !validMounts.isEmpty, !cancelled() else { return "" }

        let scanned = enrichBlockingProcesses(
            scanBlockingProcesses(mounts: validMounts),
            protectedBundleIDs: protectedBundleIDs
        )
        let freshTargets = scanned.filter { proc in
            guard proc.canGentleStop, proc.uid != 0, proc.uid == getuid() else { return false }
            return !requested.contains(proc.id)
        }
        guard !freshTargets.isEmpty else { return "" }

        for target in freshTargets {
            requested.insert(target.id)
        }
        let report = stopBlockingProcesses(
            freshTargets,
            mounts: validMounts,
            force: false,
            protectedBundleIDs: protectedBundleIDs,
            cancelled: cancelled
        )
        return report.anySignaled ? report.summary : ""
    }
}
