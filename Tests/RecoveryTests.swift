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
