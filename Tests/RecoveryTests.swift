// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct RecoveryTests {
    static func main() {
        let savedLanguage = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLanguage }
        L10n.overrideLanguage = .en

        var count = 0
        func check(_ v: Bool, _ name: String) {
            precondition(v, name)
            count += 1
            print("PASS: " + name)
        }

        let volume = Volume(
            [
                "DeviceIdentifier": "disk12s1",
                "FilesystemType": "exfat",
                "Internal": false,
                "VolumeUUID": "abc",
                "DeviceTreePath": "usb1",
            ],
            whole: "disk12"
        )
        var queue = AutoMountQueue()
        queue.observe([volume], writerReady: false, suppressed: [], now: 0)
        check(queue.next([volume], excluding: [], now: 0) == volume, "arrival queued")
        queue.complete(volume.identity, reply: Reply(ok: false, message: "busy", retryable: true), now: 0)
        check(queue.next([volume], excluding: [], now: 4) == nil, "transient retry uses backoff")
        check(queue.next([volume], excluding: [], now: 5) == volume, "transient retry resumes automatically")
        queue.complete(volume.identity, reply: Reply(ok: false, message: "busy", retryable: true), now: 5)
        _ = queue.next([volume], excluding: [], now: 25)
        queue.complete(volume.identity, reply: Reply(ok: false, message: "busy", retryable: true), now: 25)
        queue.observe([volume], writerReady: false, suppressed: [], now: 30)
        check(queue.entries.isEmpty, "three attempts exhausted without endless remount loop")

        queue = AutoMountQueue()
        queue.observe([volume], writerReady: false, suppressed: [], now: 0)
        _ = queue.next([volume], excluding: [], now: 0)
        queue.complete(volume.identity, reply: Reply(ok: false, message: "timeout", retryable: true, uncertain: true), now: 0)
        check(queue.entries.isEmpty, "uncertainty forbids automatic retry")

        var delayed = volume
        delayed.fs = ""
        queue = AutoMountQueue()
        queue.observe([delayed], writerReady: false, suppressed: [], now: 0)
        check(queue.entries.isEmpty, "unknown filesystem waits for discovery")
        queue.observe([volume], writerReady: false, suppressed: [], now: 1)
        check(queue.entries.count == 1, "delayed filesystem recognition is not lost")
        check(queue.next([volume], excluding: [volume.whole], now: 1) == nil, "ejecting disk cannot automount")
        queue.observe([volume], writerReady: false, suppressed: [volume.identity], now: 2)
        check(queue.entries.isEmpty, "intentional ejection removes queued mount")

        var ntfs = volume
        ntfs.fs = "ntfs"
        ntfs.mount = "/Volumes/Test"
        ntfs.accessKnown = true
        queue = AutoMountQueue()
        queue.observe([ntfs], writerReady: false, suppressed: [], now: 0)
        queue.observe([ntfs], writerReady: true, suppressed: [], now: 1)
        check(queue.entries.count == 1, "service recovery queues existing read-only NTFS")
        queue.observe([], writerReady: true, suppressed: [], now: 2)
        check(queue.entries.isEmpty, "disconnection removes pending operations")


        var prefs = NTFSPreferences()
        var external = ntfs
        external.mediaSession = "812"
        external.size = 64 << 20
        external.whole = "disk12"
        external.mount = "/Volumes/MountBridge-abc"
        external.readOnly = false
        var other = external
        other.id = "disk13s1"
        other.whole = "disk13"
        other.uuid = "ABC"
        other.mediaSession = "813"
        other.readOnly = true
        check(NTFSPreferences.hasClone(external, in: [external, other]) && !NTFSPreferences.hasClone(external, in: [external]),
              "duplicate UUIDs disable changing the shared preference")
        for source in ["/dev/disk13s1", "ntfs://disk13s1/test", "fskit://disk13s1"] {
            let record = MountedFilesystem(path: other.mount, source: source, kind: "ntfs", writable: false)
            check(isNativeReadOnlyNTFS(record, volume: other) && !isNativeReadOnlyNTFS(record, volume: external), "native read-only ownership matches only the current device for " + source)
        }
        let tracker = SleepReleaseTracker()
        let timeout = tracker.plan(for: [external], suppressed: [])
        tracker.finish(external.whole, Reply(ok: true, message: ""))
        check(timeout.pending.isEmpty && timeout.writable.isEmpty && timeout.blocked[external.identity] != nil, "late completion after the sleep deadline cannot authorize a wake mount")
        tracker.finish(other.whole, Reply(ok: false, message: "failed final sync", uncertain: true))
        let wake = tracker.plan(for: [external, other], suppressed: [])
        check(wake.pending == [external.identity] && wake.writable == [external.identity] && wake.blocked[other.identity] == "failed final sync", "failed sync blocks wake reopening on only the affected disk")
        let protected = tracker.plan(for: [external], suppressed: [external.identity])
        check(protected.writable.isEmpty && protected.pending == [external.identity], "wake respects a manual read-only override")
        tracker.finish(other.whole, Reply(ok: true, message: ""))
        check(tracker.plan(for: [other], suppressed: []).writable.isEmpty, "wake never upgrades a previously read-only drive")
        prefs.set(.readOnly, for: external)
        check(prefs.mode(other) == .readOnly, "a UUID restriction survives renumbering and also protects clones")
        check(!prefs.eligible(other, writerReady: true), "read-only preference never upgrades a native mount")
        other.mount = ""
        check(prefs.eligible(other, writerReady: true), "read-only preference can mount an unmounted volume")
        prefs.set(.manual, for: external)
        var policyQueue = AutoMountQueue()
        policyQueue.observe([other], writerReady: true, suppressed: [], now: 0, preferences: prefs)
        check(policyQueue.entries.isEmpty, "manual volume does not enter the queue")
        let restored = NTFSPreferences(saved: prefs.saved)
        check(restored.mode(other) == .manual && restored.mode(volume) == .automatic, "NTFS restrictions survive restart and never affect exFAT")
        other.uuid = ""
        prefs.set(.readOnly, for: other)
        check(prefs.mode(other) == .readOnly && NTFSPreferences(saved: prefs.saved).mode(other) == .automatic,
              "UUID-less policies stay in memory")
        var replacement = other
        replacement.mediaSession = "814"
        check(prefs.mode(replacement) == .automatic, "reuse of a BSD name never inherits a session preference")
        prefs.forgetSessions([other.identity])
        check(prefs.mode(other) == .automatic, "disappearance clears the attachment restriction")
        prefs.set(.automatic, for: external)
        check(prefs.saved.isEmpty, "restoring the default removes persistent identifiers")
        var live = external
        var actions = [String]()
        var release = NTFSReleaseOperations(
            current: { _ in live },
            ownsExport: { $0.mount == external.mount },
            nativeMount: { $0.mount == "/Volumes/Native" },
            drain: { v in
                actions.append("drain " + v.id)
                live.mount = ""
                return Reply(ok: true, message: "done")
            },
            releaseNative: { v in
                actions.append("release " + v.id)
                live.mount = ""
                return CommandResult(code: 0, text: "")
            },
            restore: { v in
                actions.append("ro " + v.id)
                live.mount = "/Volumes/Native"
                live.readOnly = true
                return Reply(ok: true, message: "read-only")
            },
            wait: {}
        )
        check(releaseNTFSVolume(external, restoreReadOnly: true, ops: release).ok && actions == ["drain disk12s1", "ro disk12s1"],
              "switch to read-only drains only the selected partition and confirms native access")
        actions = []
        check(releaseNTFSVolume(live, restoreReadOnly: false, ops: release).ok && actions == ["release disk12s1"],
              "unmount native read-only volume without ejecting its siblings")
        live = external
        actions = []
        live.mediaSession = "815"
        check(!releaseNTFSVolume(external, restoreReadOnly: false, ops: release).ok && actions.isEmpty, "stale menu action cannot release a replacement")
        live = external
        live.diskPilotExport = true
        check(!releaseNTFSVolume(external, restoreReadOnly: false, ops: release).ok && actions.isEmpty, "legacy mount blocks volume actions")
        live = external
        release.ownsExport = { _ in false }
        check(!releaseNTFSVolume(external, restoreReadOnly: true, ops: release).ok && actions.isEmpty, "foreign writer is never taken over")
        release.ownsExport = { _ in true }
        release.drain = { _ in Reply(ok: false, message: "busy", uncertain: true) }
        check(releaseNTFSVolume(external, restoreReadOnly: true, ops: release).uncertain == true && actions.isEmpty,
              "uncertain drain stops read-only transition")
        release.drain = { _ in live.mount = ""; live.mediaSession = "815"; return Reply(ok: true, message: "") }
        check(releaseNTFSVolume(external, restoreReadOnly: true, ops: release).uncertain == true && actions.isEmpty,
              "identity rechecked after drain and before remount")
        live = external
        release.drain = { _ in live.mount = ""; return Reply(ok: true, message: "") }
        release.restore = { _ in live.mount = "/Volumes/Native"; return Reply(ok: true, message: "wrong mode") }
        check(releaseNTFSVolume(external, restoreReadOnly: true, ops: release).uncertain == true, "unverified read-only transition is never reported as successful")
        live = external
        release.drain = { _ in Reply(ok: true, message: "delayed") }
        check(releaseNTFSVolume(external, restoreReadOnly: false, ops: release).uncertain == true, "persistent mount table entry prevents false success")
        let actual = MountedFilesystem(path: external.mount, source: "</private/var/run/mbnfs.ABCD12345678/nfs>:/MountBridge-abc", kind: "nfs", writable: true)
        let finder = MountedFilesystem(path: external.mount, source: actual.source + "/音楽", kind: "nfs", writable: true)
        let testExport = MountedFilesystem(path: external.mount, source: "</private/tmp/mbnfs.ABCD12345678/nfs>:/MountBridge-abc/音楽", kind: "nfs", writable: true)
        check(ntfsSetupBlockers([finder]) == [external.mount] && ntfsSetupBlockers([testExport]).isEmpty,
              "only the root Finder export blocks service replacement")
        let installer = MountedFilesystem(path: external.mount, source: "/dev/disk22", kind: "apfs", writable: false)
        let unrelated = MountedFilesystem(path: external.mount, source: "nas:/MountBridge-abc", kind: "nfs", writable: true)
        let legacy = MountedFilesystem(path: "/Volumes/DiskPilot-abc", source: "127.0.0.1:/DiskPilot-abc", kind: "nfs", writable: true)
        check(ntfsSetupBlockers([installer, unrelated, legacy]).isEmpty, "ordinary images, remote shares and DiskPilot exports do not block service setup")
        check(ntfsSetupBlockers([actual, actual, legacy]) == [actual.path] && ntfsSetupBlockedMessage([actual.path]).contains(actual.path),
              "setup reports the exact blocking local mount once")

        var state: Volume? = volume
        var commands: [[String]] = []
        var env = MountEnvironment(
            validate: { _ in state },
            command: { args in
                commands.append(args)
                if args.contains("readOnly") {
                    state?.mount = "/Volumes/Test"
                    state?.accessKnown = true
                    state?.readOnly = true
                    return CommandResult(code: 0, text: "")
                }
                return CommandResult(code: 1, text: "mount failed")
            },
            wait: {}
        )
        let fallback = mountNative(volume, readOnly: false, environment: env)
        check(!fallback.ok && fallback.code == ReplyCode.readOnlyFallback && fallback.message.contains("read-only") && commands.count == 2, "native failure falls back to verified read-only mount (EN + structured code)")

        L10n.withLanguage(.ru) {
            state = volume
            commands = []
            let ruFallback = mountNative(volume, readOnly: false, environment: env)
            check(!ruFallback.ok && ruFallback.code == ReplyCode.readOnlyFallback && ruFallback.message.contains("только для чтения"), "native read-only fallback localizes cleanly to Russian")
        }

        state = volume
        commands = []
        env.command = { args in
            commands.append(args)
            return CommandResult(code: -2, text: "", timedOut: true)
        }
        check(mountNative(volume, readOnly: false, environment: env).uncertain == true && commands.count == 1, "mount timeout forbids fallback")

        state = nil
        commands = []
        check(!mountNative(volume, readOnly: false, environment: env).ok && commands.isEmpty, "identity loss prevents mount")

        state = volume
        commands = []
        env.command = { args in
            commands.append(args)
            return CommandResult(code: 0, text: "")
        }
        check(mountNative(volume, readOnly: true, environment: env).uncertain == true && commands.count == 1, "command success without mount is not claimed as access")

        // AutoMountQueue.recordExternalAttempt prevents immediate duplicate auto-mount on uncertain/non-retryable reply
        queue = AutoMountQueue()
        queue.recordExternalAttempt(volume.identity, reply: Reply(ok: false, message: "timeout", retryable: true, uncertain: true), now: 10)
        queue.observe([volume], writerReady: false, suppressed: [], now: 11)
        check(queue.entries.isEmpty && queue.next([volume], excluding: [], now: 11) == nil, "recordExternalAttempt prevents immediate duplicate auto-mount on uncertain reply")

        queue = AutoMountQueue()
        queue.recordExternalAttempt(volume.identity, reply: Reply(ok: false, message: "permanent failure", retryable: false), now: 10)
        queue.observe([volume], writerReady: false, suppressed: [], now: 11)
        check(queue.entries.isEmpty && queue.next([volume], excluding: [], now: 11) == nil, "recordExternalAttempt prevents duplicate auto-mount on non-retryable reply")

        queue = AutoMountQueue()
        queue.recordExternalAttempt(volume.identity, reply: Reply(ok: false, message: "busy", retryable: true), now: 10)
        queue.observe([volume], writerReady: false, suppressed: [], now: 11)
        check(queue.next([volume], excluding: [], now: 14) == nil && queue.next([volume], excluding: [], now: 15) == volume, "recordExternalAttempt schedules backoff retry on retryable reply")

        // Manual RO mount on NTFS does not emit false "NTFS write is unavailable" warning
        var ntfsUnmounted = volume
        ntfsUnmounted.fs = "ntfs"
        ntfsUnmounted.mount = ""
        ntfsUnmounted.readOnly = true
        ntfsUnmounted.accessKnown = false
        var ntfsState: Volume? = ntfsUnmounted
        let ntfsEnv = MountEnvironment(
            validate: { _ in ntfsState },
            command: { _ in
                ntfsState?.mount = "/Volumes/NTFS"
                ntfsState?.readOnly = true
                ntfsState?.accessKnown = true
                return CommandResult(code: 0, text: "")
            },
            wait: {}
        )
        let manualNTFSRO = mountNative(ntfsUnmounted, readOnly: true, environment: ntfsEnv)
        check(
            manualNTFSRO.ok && !manualNTFSRO.message.contains("NTFS write is unavailable"),
            "manual read-only mount on NTFS does not emit false NTFS write unavailable warning"
        )
        ntfsState = ntfsUnmounted
        let normalNTFSRO = mountNative(ntfsUnmounted, readOnly: false, environment: ntfsEnv)
        check(
            normalNTFSRO.ok && normalNTFSRO.message.contains("NTFS write is unavailable"),
            "non-readOnly NTFS mount falling back to RO still notes NTFS write unavailable"
        )

        // mountNative enriches empty fs via volumeInfo before rejecting with unsupported
        var unknownFS = volume
        unknownFS.fs = ""
        unknownFS.mount = ""
        var unknownState: Volume? = unknownFS
        var enrichCommands: [[String]] = []
        let enrichEnv = MountEnvironment(
            validate: { _ in unknownState },
            command: { args in
                enrichCommands.append(args)
                unknownState?.fs = "exfat"
                unknownState?.mount = "/Volumes/Enriched"
                unknownState?.readOnly = true
                unknownState?.accessKnown = true
                return CommandResult(code: 0, text: "")
            },
            wait: {},
            volumeInfo: { _ in ["FilesystemType": "exfat", "VolumeName": "Enriched"] }
        )
        let enrichedReply = mountNative(unknownFS, readOnly: true, environment: enrichEnv)
        check(
            enrichedReply.ok && enrichCommands == [["mount", "readOnly", "disk12s1"]],
            "mountNative enriches empty fs via volumeInfo before mounting read-only"
        )

        print("\(count) recovery tests passed")
    }
}
