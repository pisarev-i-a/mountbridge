// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct EjectionTests {
    static func main() throws {
        let savedLanguage = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLanguage }
        L10n.overrideLanguage = .en

        var count = 0
        func check(_ value: Bool, _ name: String) {
            precondition(value, name)
            count += 1
            print("PASS: \(name)")
        }

        final class Scenario {
            var snapshots: [EjectSnapshot] = [.present(fingerprint: "A", mounts: ["/Volumes/Test"])]
            var results: [CommandResult] = [CommandResult(code: 0, text: "")]
            var commands = 0
            var reads = 0
            var diagnostics = 0
            var clock = 0.0
            var token = EjectCancellation()
            var onCommand: (() -> Void)?
            var onWait: (() -> Void)?
            var timeoutValues: [Double] = []

            func env() -> EjectEnvironment {
                EjectEnvironment(
                    snapshot: {
                        self.reads += 1
                        return self.snapshots.count > 1 ? self.snapshots.removeFirst() : self.snapshots[0]
                    },
                    command: { timeout in
                        self.commands += 1
                        self.timeoutValues.append(timeout)
                        self.onCommand?()
                        return self.results.count > 1 ? self.results.removeFirst() : self.results[0]
                    },
                    blockers: { _, _ in
                        self.diagnostics += 1
                        return "Copy in progress."
                    },
                    now: { self.clock },
                    wait: {
                        self.clock += $0
                        self.onWait?()
                    }
                )
            }

            func perform(_ maxWait: Double = 600) -> EjectResult {
                EjectEngine(maxWait: maxWait).perform(environment: env(), cancellation: token) { _ in }
            }
        }

        let a = Scenario(); a.snapshots += [.absent]
        check(a.perform().outcome == .ejected && a.commands == 1, "confirmed successful eject")
        let b = Scenario(); b.snapshots += [.present(fingerprint: "A", mounts: []), .absent]
        b.results = [CommandResult(code: 1, text: "Unmount was dissented by PID 27138 (/usr/bin/rsync)"), CommandResult(code: 0, text: "")]
        check(b.perform().outcome == .ejected && b.commands == 2 && b.diagnostics == 1, "busy copying retries then ejects")
        let c = Scenario(); c.results = [CommandResult(code: -2, text: "busy", timedOut: true)]
        check(c.perform().outcome == .uncertain && c.commands == 1 && c.diagnostics == 0, "timeout never retries even with busy output")
        let d = Scenario(); d.results = [CommandResult(code: 1, text: "busy")]; d.snapshots += [.present(fingerprint: "B", mounts: [])]
        check(d.perform().outcome == .changed && d.commands == 1, "replacement between attempts is never ejected")
        let e = Scenario(); e.token.cancel()
        check(e.perform().outcome == .cancelled && e.commands == 0, "cancel before request")
        let f = Scenario(); f.results = [CommandResult(code: 1, text: "busy")]; f.onWait = { f.token.cancel() }
        check(f.perform().outcome == .cancelled && f.commands == 1, "cancel while waiting prevents retry")
        let g = Scenario(); g.onCommand = { g.token.cancel() }; g.snapshots += [.absent]
        check(g.perform().outcome == .ejected, "cancel cannot undo successful kernel request")
        let h = Scenario(); h.results = [CommandResult(code: 1, text: "busy")]; h.onCommand = { h.token.cancel() }
        check(h.perform().outcome == .cancelled && h.diagnostics == 0, "cancellation after failed request skips diagnostics")
        let i = Scenario(); i.results = [CommandResult(code: 1, text: "busy")]
        check(i.perform(7).outcome == .busy && i.commands == 3 && i.clock == 7, "retry budget is bounded")
        check(i.timeoutValues == [7, 4, 1], "request timeout fits remaining budget")
        let j = Scenario(); j.results = [CommandResult(code: 1, text: "I/O error")]
        check(j.perform().outcome == .failed && j.commands == 1, "I/O error is not retried")
        let k = Scenario(); k.snapshots = [.unavailable]
        check(k.perform().outcome == .uncertain && k.commands == 0, "inventory failure fails closed")
        let l = Scenario(); l.snapshots = [.absent]
        check(l.perform().outcome == .changed && l.commands == 0, "unplug before operation is not success")
        let m = Scenario()
        check(m.perform().outcome == .uncertain && m.commands == 1 && m.reads == 6, "command success without disappearance is uncertain")
        let n = Scenario(); n.snapshots += [.unavailable]
        check(n.perform().outcome == .uncertain, "post-eject verification failure is not success")
        let o = Scenario(); o.snapshots += [.present(fingerprint: "B", mounts: [])]
        check(o.perform().outcome == .changed, "replacement after successful command is reported")
        let p = Scenario(); p.results = [CommandResult(code: 1, text: "busy")]; p.snapshots += [.absent]
        check(p.perform().outcome == .changed && p.commands == 1, "unplug during busy wait stops retries")

        let processes = blockingProcesses("p42\ncFinder\nf1\nn/private/secret.txt\np42\ncFinder\np123\ncrsync\npbad\ncbad\n")
        check(processes == ["Finder (PID 42)", "rsync (PID 123)"], "blockers are deduplicated without file names")
        do {
            var legacy = Volume(["DeviceIdentifier": "disk12s1", "FilesystemType": "ntfs",
                                 "Internal": false, "VolumeUUID": "TEST-UUID", "DiskPilotExport": true],
                                whole: "disk12")
            let path = "/Volumes/DiskPilot-TEST-UUID"
            let record = MountedFilesystem(path: path, source: "127.0.0.1:/DiskPilot-TEST-UUID",
                                           kind: "nfs", writable: true, fsid0: 41, fsid1: 9)
            func folders(_ output: String?) -> [String] {
                legacyWorkingDirectoryBlockers(legacy, mounts: { [record] }, listing: { output })
            }
            let listing = """
            p1234
            cPython
            fcwd
            n\(path)/private/user.txt
            p42
            cFinder
            n\(path)
            p1234
            cPython
            n\(path)/another
            p999
            cOther
            n\(path)-clone/test
            p8080
            cEditor
            f10
            n\(path)/open-file
            """
            check(folders(listing) == ["Finder (42)", "Python (1234)"],
                  "legacy CWD blockers require an exact root or descendant, deduplicate PIDs and omit paths")
            check(folders("p1\ncX\nn\(path)/../private\np2\nn\(path)\npbad\ncBad\nn\(path)").isEmpty,
                  "malformed process records and parent traversal cannot become blockers")
            check(folders("p4\nc/Users/secrets/Test\nn\(path)\np5\ncUnsafe\tname\nn\(path)").isEmpty,
                  "CWD diagnostics reject path-like and control-bearing process names")
            check(folders(nil).isEmpty, "no blocker claim when the process list is unavailable")
            let foreign = MountedFilesystem(path: path, source: "server:/DiskPilot-TEST-UUID", kind: "nfs", writable: true)
            for records in [[], [foreign], [record, foreign]] {
                check(legacyWorkingDirectoryBlockers(legacy, mounts: { records },
                    listing: { fatalError("no scan without an unambiguous local export") }).isEmpty,
                    "missing, foreign and stacked exports skip the scan")
            }
            var changed = false
            var replacement = record
            replacement.fsid0 += 1
            check(legacyWorkingDirectoryBlockers(legacy, mounts: { [changed ? replacement : record] },
                listing: { changed = true; return listing }).isEmpty,
                "a replacement filesystem invalidates a CWD snapshot")
            legacy.diskPilotExport = false
            check(legacyWorkingDirectoryBlockers(legacy, mounts: { fatalError("no inspection") },
                listing: { fatalError("no scan") }).isEmpty, "no CWD inspection for an ordinary drive")
        }

        let volume = Volume(["DeviceIdentifier": "disk12s1", "FilesystemType": "ntfs"], whole: "disk12")
        check(mountArguments(volume, readOnly: false) == ["mount", "readOnly", "disk12s1"], "NTFS requests always use readOnly")
        check(!busyResult(CommandResult(code: 1, text: "permission denied")), "permission errors not classified as busy")

        let generic = Scenario()
        generic.snapshots += [.present(fingerprint: "A", mounts: []), .present(fingerprint: "A", mounts: []), .present(fingerprint: "A", mounts: [])]
        generic.results = [CommandResult(code: 1, text: "Unmount of disk6 failed: at least one volume could not be unmounted"), CommandResult(code: 0, text: "Disk ejected")]
        check(generic.perform().ok && generic.commands == 2, "HDD1 generic unmount refusal retries; retained USB device confirms after two unmounted checks")
        check(!busyResult(CommandResult(code: 1, text: "I/O error: at least one volume could not be unmounted")), "hardware error takes precedence over generic unmount refusal")
        check(!busyResult(CommandResult(code: 0, text: "busy")), "successful command cannot be busy")

        let releases = Scenario(); releases.results = [CommandResult(code: 1, text: "busy")]
        var released = 0
        var releaseEnv = releases.env()
        releaseEnv.releaseBlockers = { _ in released += 1; releases.token.cancel(); return "quit requested" }
        _ = EjectEngine().perform(environment: releaseEnv, cancellation: releases.token) { _ in }
        check(released == 1 && releases.commands == 1, "release is followed by cancellation-aware ordinary retry")

        let changedRelease = Scenario(); changedRelease.results = [CommandResult(code: 1, text: "busy")]; changedRelease.snapshots += [.present(fingerprint: "B", mounts: [])]
        var changedEnv = changedRelease.env()
        changedEnv.releaseBlockers = { _ in released += 1; return "" }
        _ = EjectEngine().perform(environment: changedEnv, cancellation: changedRelease.token) { _ in }
        check(released == 1, "replacement prevents blocker closure")

        // Pre-eject cleanup hook runs once before first eject attempt
        let cleanupScenario = Scenario()
        cleanupScenario.snapshots += [.present(fingerprint: "A", mounts: ["/Volumes/Test"]), .absent]
        cleanupScenario.results = [CommandResult(code: 1, text: "busy"), CommandResult(code: 0, text: "")]
        var cleanupCalls = 0
        var cleanupEnv = cleanupScenario.env()
        cleanupEnv.preEjectCleanup = { mounts in
            if mounts == ["/Volumes/Test"] { cleanupCalls += 1 }
        }
        let cleanupRes = EjectEngine().perform(environment: cleanupEnv, cancellation: cleanupScenario.token) { _ in }
        check(cleanupRes.ok && cleanupCalls == 1, "preEjectCleanup hook runs once before ejecting")

        // Structured ReplyCode.driverDraining polling in unmountLocalNTFSWithDrain
        var drainCalls = 0
        let drained = unmountLocalNTFSWithDrain(
            volume,
            cancellation: nil,
            maxWait: 5,
            call: { _, _ in
                drainCalls += 1
                if drainCalls == 1 {
                    return Reply(ok: false, message: "Still draining", uncertain: true, code: ReplyCode.driverDraining)
                }
                return Reply(ok: true, message: "Unmounted", code: ReplyCode.ok)
            },
            hasReceipt: { _ in drainCalls < 2 }
        )
        check(drained.ok && drainCalls == 2, "unmountLocalNTFSWithDrain polls cleanly on structured driverDraining code")

        // Reliability HIGH-3: 41-second slow NTFS drain never starves final diskutil eject timeout
        let slowNTFS = Volume(
            [
                "DeviceIdentifier": "disk12s1",
                "FilesystemType": "ntfs",
                "Internal": false,
                "VolumeUUID": "SLOW-DRAIN-UUID",
                "MediaSession": "301",
                "DeviceTreePath": "usb1",
            ],
            whole: "disk12"
        )
        let slowReceipt = NTFSLocalMount(
            device: slowNTFS.id,
            identity: slowNTFS.identity,
            path: "/Volumes/MountBridge-SLOW-DRAIN-UUID",
            source: "127.0.0.1:/MountBridge-SLOW-DRAIN-UUID"
        )
        let slowInventory = Inventory(volumes: [slowNTFS], wholes: ["disk12"], error: nil)
        var slowClock = 0.0
        var capturedDrainBudget = 0.0
        var capturedEjectTimeout = 0.0
        var ejectCalledAfterDrain = false
        let slowDrainCancel = EjectCancellation()
        var slowSnapshots: [EjectSnapshot] = [
            .present(fingerprint: "HDD-USB", mounts: ["/Volumes/MountBridge-SLOW-DRAIN-UUID"]),
            .absent,
        ]
        let slowEnv = EjectEnvironment(
            snapshot: {
                slowSnapshots.count > 1 ? slowSnapshots.removeFirst() : slowSnapshots[0]
            },
            command: { timeout in
                executeEjectCommand(
                    slowNTFS,
                    timeout: timeout,
                    cancellation: slowDrainCancel,
                    readInventory: { slowInventory },
                    receiptFor: { $0 == slowNTFS.id && slowClock == 0 ? slowReceipt : nil },
                    guardHeld: { _ in false },
                    drainLocalNTFS: { _, _, maxWait in
                        capturedDrainBudget = maxWait
                        slowClock += 41.0
                        return Reply(ok: true, message: "Local NTFS volume unmounted.", code: ReplyCode.ok)
                    },
                    runEject: { whole, ejectTimeout in
                        ejectCalledAfterDrain = (whole == slowNTFS.whole)
                        capturedEjectTimeout = ejectTimeout
                        return CommandResult(code: 0, text: "Disk ejected")
                    }
                )
            },
            blockers: { _, _ in "" },
            now: { slowClock },
            wait: { slowClock += $0 }
        )
        let slowEjectResult = EjectEngine(maxWait: 600).perform(environment: slowEnv, cancellation: slowDrainCancel) { _ in }
        check(
            slowEjectResult.outcome == .ejected
                && ejectCalledAfterDrain
                && capturedDrainBudget == 70.0
                && capturedEjectTimeout == 40.0,
            "41-second slow NTFS drain succeeds and grants a fresh 40s timeout to final diskutil eject (HIGH-3)"
        )

        do {
            func verified(_ v: Volume, receipt: NTFSLocalMount? = nil, locked: Bool = false) -> Bool {
                reverifiedUnmountTarget([slowNTFS],
                        readInventory: { Inventory(volumes: [v], wholes: [v.whole]) },
                        receiptFor: { _ in receipt }, guardHeld: { _ in locked })
            }
            check(verified(slowNTFS), "unchanged attachment can unmount after a clean drain")
            check(!verified(slowNTFS, locked: true), "sleep cannot bypass a guard still draining without a receipt")
            check(!verified(slowNTFS, receipt: slowReceipt), "sleep cannot bypass a newly started writer")
            var replugged = slowNTFS
            replugged.mediaSession = "302"
            check(!verified(replugged), "sleep never unmounts a recycled BSD name")
            func initialSnapshot(_ inventoryVolume: Volume, live: Volume, first: Bool = true) -> Bool {
                let snapshot = ejectSnapshot(slowNTFS, requireSelection: first,
                    readInventory: { Inventory(volumes: [inventoryVolume], wholes: [slowNTFS.whole]) },
                    readMounts: { [MountedFilesystem(path: "/", source: "/dev/disk1s1", kind: "apfs", writable: false)] },
                    describe: { id, _ in
                        ["DeviceIdentifier": id, "Internal": false, "VirtualOrPhysical": "Physical",
                         "MediaSession": id == slowNTFS.whole ? "300" : live.mediaSession,
                         "DeviceTreePath": live.devicePath, "VolumeUUID": live.uuid]
                    })
                if case .present = snapshot { return true }
                return false
            }
            check(initialSnapshot(slowNTFS, live: slowNTFS), "eject may pin the selected attachment")
            check(!initialSnapshot(replugged, live: replugged), "queued eject refuses a reused BSD name before metadata cleanup")
            check(!initialSnapshot(slowNTFS, live: replugged), "eject refuses stale inventory if the live session changed")
            var replaced = slowNTFS
            replaced.diskPilotExport = true
            check(!verified(replaced), "sleep respects DiskPilot acquiring the device during drain")

            func afterDrain(_ new: Volume, guardHeld: Bool = false, renewed: Bool = false) -> CommandResult {
                var drained = false
                return executeEjectCommand(
                    slowNTFS, timeout: 40, cancellation: EjectCancellation(),
                    readInventory: { Inventory(volumes: [drained ? new : slowNTFS], wholes: [slowNTFS.whole]) },
                    receiptFor: { _ in !drained || renewed ? slowReceipt : nil },
                    guardHeld: { _ in guardHeld },
                    drainLocalNTFS: { _, _, _ in drained = true; return Reply(ok: true, message: "drained") },
                    runEject: { _, _ in fatalError("changed attachment must never be ejected") }
                )
            }
            check(afterDrain(replugged).code != 0, "reverify media session after NTFS drain before whole-disk eject")
            check(afterDrain(replaced).code != 0, "new DiskPilot export cancels whole-disk eject")
            check(afterDrain(slowNTFS, renewed: true).code != 0, "a new writer blocks whole-disk eject")
            check(afterDrain(slowNTFS, guardHeld: true).code != 0, "an active device lock blocks whole-disk eject")
            let missingReceipt = unmountLocalNTFSWithDrain(slowNTFS, maxWait: 1, call: { _, _ in
                Reply(ok: false, message: "draining", uncertain: true, code: ReplyCode.driverDraining)
            }, hasReceipt: { _ in false }, guardHeld: { _ in true })
            check(!missingReceipt.ok && missingReceipt.uncertain == true,
                  "a missing receipt alone never confirms that write-back stopped")
        }

        // diskutil -69673 unable-to-unmount error classified as busy
        check(
            busyResult(CommandResult(code: 1, text: "Error: -69673: Unable to unmount volume for repair")),
            "diskutil -69673 unable-to-unmount error is classified as busy"
        )

        // cleanVolumeMacJunk safety boundaries & symlink protection
        check(!isSafeVolumeMountPath("/"), "root path rejected for Mac junk cleanup")
        check(!isSafeVolumeMountPath("/Volumes"), "/Volumes itself rejected")
        check(!isSafeVolumeMountPath("/Volumes/"), "trailing /Volumes/ rejected")
        check(!isSafeVolumeMountPath("/Volumes/../tmp"), "path traversal rejected")
        check(!isSafeVolumeMountPath("/tmp/fake"), "non-/Volumes path rejected")
        check(isSafeVolumeMountPath("/Volumes/MyDrive"), "valid /Volumes mount path accepted")

        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("MountBridge-JunkTest-\(UUID().uuidString)")
        let fakeVol = sandbox.appendingPathComponent("FakeVolume")
        let outsideVictim = sandbox.appendingPathComponent("OutsideVictim")
        try fm.createDirectory(at: fakeVol, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideVictim, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        // Put files outside the volume to prove symlinks can NEVER escape into OutsideVictim
        let victimKeep = outsideVictim.appendingPathComponent("precious.txt")
        let victimDS = outsideVictim.appendingPathComponent(".DS_Store")
        try Data("do-not-delete".utf8).write(to: victimKeep)
        try Data("outside-ds".utf8).write(to: victimDS)

        // cleanVolumeMacJunk must refuse temp paths outside /Volumes/
        try Data("junk".utf8).write(to: fakeVol.appendingPathComponent(".DS_Store"))
        check(cleanVolumeMacJunk(at: fakeVol.path) == 0 && fm.fileExists(atPath: fakeVol.appendingPathComponent(".DS_Store").path), "cleanVolumeMacJunk refuses paths outside /Volumes/")

        // Populate fake volume with Mac junk, user files, nested junk, and malicious symlinks
        try Data("ad".utf8).write(to: fakeVol.appendingPathComponent("._photo.jpg"))
        try Data("keep".utf8).write(to: fakeVol.appendingPathComponent("photo.jpg"))
        let nestedDir = fakeVol.appendingPathComponent("Docs")
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: false)
        try Data("nested-ds".utf8).write(to: nestedDir.appendingPathComponent(".DS_Store"))
        try Data("nested-ad".utf8).write(to: nestedDir.appendingPathComponent("._report.pdf"))
        try Data("report".utf8).write(to: nestedDir.appendingPathComponent("report.pdf"))

        let spotlight = fakeVol.appendingPathComponent(".Spotlight-V100")
        let trashes = fakeVol.appendingPathComponent(".Trashes")
        let fsevents = fakeVol.appendingPathComponent(".fseventsd")
        try fm.createDirectory(at: spotlight, withIntermediateDirectories: false)
        try Data("idx".utf8).write(to: spotlight.appendingPathComponent("store.db"))
        try fm.createDirectory(at: trashes, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: trashes.appendingPathComponent("escape-link"), withDestinationURL: outsideVictim)
        try fm.createDirectory(at: fsevents, withIntermediateDirectories: false)
        try Data("ev".utf8).write(to: fsevents.appendingPathComponent("00000001"))

        // Symlinked subdirectory pointing outside must never be traversed
        try fm.createSymbolicLink(at: fakeVol.appendingPathComponent("LinkedOutside"), withDestinationURL: outsideVictim)

        var cleanupProgressMessages: [String] = []
        let removedCount = cleanMacJunkUnderDirectory(at: fakeVol.path, progress: { msg in
            cleanupProgressMessages.append(msg)
        })
        check(
            cleanupProgressMessages == [L("eject.progress.cleaning_metadata", "Removing macOS metadata files…")],
            "cleanMacJunkUnderDirectory reports dedicated cleaning_metadata progress string instead of settings toggle text"
        )
        check(removedCount == 7, "cleanMacJunkUnderDirectory removes all 7 Mac junk items (.DS_Store, ._*, .Spotlight-V100, .Trashes, .fseventsd)")
        check(!fm.fileExists(atPath: fakeVol.appendingPathComponent(".DS_Store").path), "root .DS_Store removed")
        check(!fm.fileExists(atPath: fakeVol.appendingPathComponent("._photo.jpg").path), "root AppleDouble removed")
        check(!fm.fileExists(atPath: nestedDir.appendingPathComponent(".DS_Store").path), "nested .DS_Store removed")
        check(!fm.fileExists(atPath: nestedDir.appendingPathComponent("._report.pdf").path), "nested AppleDouble removed")
        check(!fm.fileExists(atPath: spotlight.path) && !fm.fileExists(atPath: trashes.path) && !fm.fileExists(atPath: fsevents.path), "root Mac metadata folders removed")
        check(fm.fileExists(atPath: fakeVol.appendingPathComponent("photo.jpg").path) && fm.fileExists(atPath: nestedDir.appendingPathComponent("report.pdf").path), "user files untouched")
        check(fm.fileExists(atPath: victimKeep.path) && fm.fileExists(atPath: victimDS.path), "symlink targets outside volume are completely untouched")

        // BlockerProtection: default protects ONLY Finder (no hardcoded AI apps), plus custom UserDefaults list
        let suiteName = "io.github.mountbridge.blocker.test.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }
        let defaultsOnly = BlockerProtection.configuredBundleIDs(defaults: testDefaults)
        check(defaultsOnly == Set(["com.apple.finder"]), "default blocker protection includes only Finder")
        check(!shouldProtectBlocker(bundleID: "com.openai." + "chat", protectedBundleIDs: defaultsOnly), "no hardcoded third-party apps (Chat)")
        check(!shouldProtectBlocker(bundleID: "com.openai." + "codex", protectedBundleIDs: defaultsOnly), "no hardcoded third-party apps (CLI)")
        check(!shouldProtectBlocker(bundleID: "com.anthropic." + "claudefordesktop", protectedBundleIDs: defaultsOnly), "no hardcoded third-party apps (Desktop)")
        BlockerProtection.setCustomBundleIDs(["com.example.editor", "  ", "com.example.music"], defaults: testDefaults)
        let configured = BlockerProtection.configuredBundleIDs(defaults: testDefaults)
        check(configured == Set(["com.apple.finder", "com.example.editor", "com.example.music"]), "custom protected blocker bundle IDs persist and merge with Finder")
        check(shouldProtectBlocker(bundleID: "com.example.editor", protectedBundleIDs: configured), "custom protected bundle ID is respected")

        let cancellation = EjectCancellation()
        let start = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { cancellation.cancel() }
        cancellation.wait(3)
        check(ProcessInfo.processInfo.systemUptime - start < 1, "cancel wakes waiting thread promptly")

        // EjectCancellation.wake() wakes waiter promptly WITHOUT setting cancelled
        let waker = EjectCancellation()
        let wakeStart = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { waker.wake() }
        waker.wait(3)
        check(
            ProcessInfo.processInfo.systemUptime - wakeStart < 1 && !waker.cancelled,
            "EjectCancellation.wake() wakes waiting thread promptly without setting cancelled"
        )

        // Multi-partition eject retry succeeds when primary APFS partition disappears during partial teardown
        let apfsPrimary = Volume(
            [
                "DeviceIdentifier": "disk15s1",
                "FilesystemType": "apfs",
                "Internal": false,
                "VolumeUUID": "APFS-VOL-1",
                "DeviceTreePath": "usb-multi",
                "MediaSession": "501",
            ],
            whole: "disk12"
        )
        let remainingSibling = Volume(
            [
                "DeviceIdentifier": "disk12s3",
                "FilesystemType": "exfat",
                "Internal": false,
                "VolumeUUID": "EXFAT-SIB-2",
                "DeviceTreePath": "usb-multi",
                "MediaSession": "502",
            ],
            whole: "disk12"
        )
        let wholeDesc: [String: Any] = [
            "DeviceIdentifier": "disk12",
            "MediaSession": "500",
            "DeviceTreePath": "usb-multi",
            "DiskUUID": "WHOLE-UUID-12",
            "MediaName": "DualDisk",
            "TotalSize": NSNumber(value: Int64(1_000_000_000_000)),
        ]
        let expectedFP = physicalFingerprint(wholeDesc)
        let partialTeardownInventory = Inventory(volumes: [remainingSibling], wholes: ["disk12"], error: nil)
        var multiEjectCalled = false
        let multiRetryRes = executeEjectCommand(
            apfsPrimary,
            timeout: 40,
            cancellation: EjectCancellation(),
            expectedPhysicalFingerprint: expectedFP,
            readInventory: { partialTeardownInventory },
            describeWhole: { $0 == "disk12" ? wholeDesc : nil },
            receiptFor: { _ in nil },
            runEject: { whole, _ in
                multiEjectCalled = (whole == "disk12")
                return CommandResult(code: 0, text: "Disk ejected")
            }
        )
        check(
            multiRetryRes.code == 0 && multiEjectCalled,
            "multi-partition eject retry succeeds after partial APFS teardown while whole physical fingerprint matches"
        )

        var swappedWholeDesc = wholeDesc
        swappedWholeDesc["MediaSession"] = "999"
        var swappedEjectCalled = false
        let swappedRetryRes = executeEjectCommand(
            apfsPrimary,
            timeout: 40,
            cancellation: EjectCancellation(),
            expectedPhysicalFingerprint: expectedFP,
            readInventory: { partialTeardownInventory },
            describeWhole: { $0 == "disk12" ? swappedWholeDesc : nil },
            receiptFor: { _ in nil },
            runEject: { _, _ in
                swappedEjectCalled = true
                return CommandResult(code: 0, text: "")
            }
        )
        check(
            swappedRetryRes.code != 0 && !swappedEjectCalled,
            "multi-partition eject retry fails closed if physical whole-disk fingerprint changed"
        )

        // cleanVolumeMacJunk skips RO mounts and macOS-native apfs/hfs; cleanMacJunkUnderDirectory honors cancellation & timeBudget
        check(!shouldCleanMacJunkFilesystem(kind: "exfat", writable: false), "cleanVolumeMacJunk skips read-only ExFAT mounts")
        check(!shouldCleanMacJunkFilesystem(kind: "ntfs", writable: false), "cleanVolumeMacJunk skips read-only NTFS mounts")
        check(!shouldCleanMacJunkFilesystem(kind: "apfs", writable: true), "cleanVolumeMacJunk skips macOS-native APFS mounts")
        check(!shouldCleanMacJunkFilesystem(kind: "hfs", writable: true), "cleanVolumeMacJunk skips macOS-native HFS+ mounts")
        check(shouldCleanMacJunkFilesystem(kind: "exfat", writable: true) && shouldCleanMacJunkFilesystem(kind: "lifs", writable: true), "cleanVolumeMacJunk allows writable ExFAT and LiveFS mounts")
        check(cleanVolumeMacJunk(at: "/Volumes/LockedSD", inspectMount: { _ in ("exfat", false) }) == 0, "cleanVolumeMacJunk returns 0 on read-only mount")
        check(cleanVolumeMacJunk(at: "/Volumes/TimeMachine", inspectMount: { _ in ("apfs", true) }) == 0, "cleanVolumeMacJunk returns 0 on APFS mount")

        let cancelDir = sandbox.appendingPathComponent("CancelJunk")
        try fm.createDirectory(at: cancelDir, withIntermediateDirectories: true)
        let cancelDS = cancelDir.appendingPathComponent(".DS_Store")
        try Data("junk".utf8).write(to: cancelDS)
        let preCancelled = EjectCancellation()
        preCancelled.cancel()
        check(
            cleanMacJunkUnderDirectory(at: cancelDir.path, cancellation: preCancelled) == 0
                && fm.fileExists(atPath: cancelDS.path),
            "cleanMacJunkUnderDirectory honors cancellation without modifying files"
        )
        check(
            cleanMacJunkUnderDirectory(at: cancelDir.path, timeBudget: 0) == 0
                && fm.fileExists(atPath: cancelDS.path),
            "cleanMacJunkUnderDirectory honors expired timeBudget"
        )

        // Pre-eject cleanup does not consume the 10-minute eject retry deadline
        let budgetScenario = Scenario()
        budgetScenario.results = [CommandResult(code: 1, text: "busy")]
        var budgetEnv = budgetScenario.env()
        budgetEnv.preEjectCleanup = { _ in budgetScenario.clock += 10.0 }
        let budgetRes = EjectEngine(maxWait: 7).perform(environment: budgetEnv, cancellation: budgetScenario.token) { _ in }
        check(
            budgetRes.outcome == .busy && budgetScenario.commands == 3 && budgetScenario.clock == 17.0,
            "eject retry deadline starts after pre-eject cleanup finishes"
        )

        // Bounded sleep NTFS unmount derives callTimeout and Request.unmountTimeout from maxWait
        var capturedSleepTimeout = 0
        var capturedRequestTimeout: Int? = nil
        _ = unmountLocalNTFSWithDrain(
            volume,
            cancellation: nil,
            maxWait: 5,
            call: { req, callTimeout in
                capturedSleepTimeout = callTimeout
                capturedRequestTimeout = req.unmountTimeout
                return Reply(ok: true, message: "Unmounted", code: ReplyCode.ok)
            },
            hasReceipt: { _ in false }
        )
        check(
            capturedSleepTimeout == 7 && capturedRequestTimeout == 5,
            "unmountLocalNTFSWithDrain bounds callTimeout and unmountTimeout to maxWait for sleep safety"
        )

        let uncertainCase = Scenario()
        let warning = "Не удалось подтвердить завершение записи. Не отключайте кабель."
        uncertainCase.results = [executeEjectCommand(
            slowNTFS, timeout: 40, cancellation: EjectCancellation(), readInventory: { slowInventory },
            receiptFor: { _ in slowReceipt }, drainLocalNTFS: { _, _, _ in
                Reply(ok: false, message: warning, uncertain: true, code: ReplyCode.uncertain)
            }, runEject: { _, _ in fatalError("eject after failed close") }
        )]
        let uncertainClose = uncertainCase.perform()
        check(uncertainCase.commands == 1 && uncertainClose.outcome == .uncertain && uncertainClose.message == warning,
              "failed driver close stops eject and preserves the original localized warning")

        // Busy NTFS helper reply sets structured busy flag without prepending English "Resource busy: "
        let busyHelperRes = executeEjectCommand(
            slowNTFS,
            timeout: 40,
            cancellation: EjectCancellation(),
            readInventory: { slowInventory },
            receiptFor: { $0 == slowNTFS.id ? slowReceipt : nil },
            drainLocalNTFS: { _, _, _ in
                Reply(ok: false, message: "Том используется другим приложением.", retryable: true, code: ReplyCode.busy)
            },
            runEject: { _, _ in CommandResult(code: 0, text: "") }
        )
        check(
            busyHelperRes.code != 0
                && !busyHelperRes.text.contains("Resource busy:")
                && busyHelperRes.text == "Том используется другим приложением."
                && busyResult(busyHelperRes),
            "executeEjectCommand preserves localized busy reply without prepending English prefix"
        )

        print("\(count) ejection tests passed")
    }
}
