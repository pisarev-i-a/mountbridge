// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin

func blockerPIDs(_ output: String) -> Set<pid_t> {
    Set(
        output
            .split(separator: "\n")
            .filter { $0.first == "p" }
            .compactMap { Int32($0.dropFirst()) }
            .filter { $0 > 1 }
    )
}

func executableOnVolume(_ executable: String, mounts: [String]) -> Bool {
    mounts.contains { $0.hasPrefix("/Volumes/") && executable.hasPrefix($0 + "/") }
}

/// Enabled explicitly in settings. No forced quit, global UI or keyboard control.
/// Apps get their usual Quit request; standalone executables must live on the target disk.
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
        var pids = Set<pid_t>()
        var messages: [String] = []
        let validMounts = Array(Set(mounts.filter { $0.hasPrefix("/Volumes/") }).sorted().prefix(8))
        guard !validMounts.isEmpty, !cancelled() else { return "" }

        let scan = run("/usr/sbin/lsof", ["-nP", "-Fp", "+f", "--"] + validMounts, timeout: 5)
        if !scan.timedOut {
            pids.formUnion(blockerPIDs(scan.text))
        }

        for pid in pids.sorted().prefix(16) where pid != getpid() && pid != getppid() && !cancelled() {
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let executable = String(cString: path)
            let key = "\(pid)|\(executable)"
            guard !requested.contains(key) else { continue }

            // Recheck that this exact process still holds a volume before acting.
            let recheck = run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-Fp", "+f", "--"] + validMounts, timeout: 4)
            guard !recheck.timedOut && blockerPIDs(recheck.text).contains(pid) else { continue }

            var again = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &again, UInt32(again.count)) > 0,
                  String(cString: again) == executable else {
                continue
            }

            let app = NSRunningApplication(processIdentifier: pid)
            if shouldProtectBlocker(bundleID: app?.bundleIdentifier, protectedBundleIDs: protectedBundleIDs) {
                continue
            }
            guard !cancelled() else { break }

            if let app, app.activationPolicy == .regular {
                requested.insert(key)
                var accepted = false
                if Thread.isMainThread {
                    accepted = app.terminate()
                } else {
                    DispatchQueue.main.sync {
                        accepted = app.terminate()
                    }
                }
                if accepted {
                    let appName = app.localizedName ?? L("blocker.app_fallback", "application")
                    messages.append(L("blocker.app_quit", "Requested quit for %@ (PID %d).", appName, pid))
                }
            } else if executableOnVolume(executable, mounts: validMounts) {
                requested.insert(key)
                if kill(pid, SIGTERM) == 0 {
                    messages.append(L("blocker.disk_proc_term", "Sent termination signal to program running from disk (PID %d).", pid))
                }
            }
        }
        return messages.joined(separator: " ")
    }
}
