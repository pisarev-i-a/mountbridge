// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

@main struct MaintenanceTests {
    static func main() throws {
        let savedLanguage = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLanguage }
        L10n.overrideLanguage = .en

        var n = 0
        func check(_ value: Bool, _ name: String) {
            precondition(value, name)
            n += 1
            print("PASS: " + name)
        }

        let volume = Volume(
            [
                "DeviceIdentifier": "disk12s1",
                "VolumeName": "Fixture",
                "FilesystemType": "exfat",
                "Internal": false,
                "VolumeUUID": "ABC",
                "DeviceTreePath": "USB",
                "MediaSession": "1",
            ],
            whole: "disk12"
        )
        check(repairSupported(volume), "exFAT filesystem repair supported")
        var other = volume; other.fs = "ntfs"; check(!repairSupported(other), "NTFS never sent to native repair")
        let ordinary = overview(other, info: [:])
        check(ordinary.kind == .overview && ordinary.title.contains(other.accessLabel) &&
              !ordinary.title.contains("Windows") && !ordinary.repairAllowed,
              "an NTFS summary describes access without diagnosing corruption or enabling repair")
        let ntfsWithIssue = overview(other, info: [:], issue: "Windows hibernation flag detected")
        check(
            ntfsWithIssue.kind == .overview && ntfsWithIssue.detail.contains("Windows hibernation flag detected"),
            "NTFS overview preserves latest issue detail"
        )
        do {
            var legacy = other
            legacy.mount = "/Volumes/Native"
            legacy.accessKnown = true
            legacy.readOnly = true
            legacy.diskPilotExport = true
            let report = overview(legacy, info: ["SMARTStatus": "Failed"], issue: "Device not configured")
            check(report.kind == .blocked && report.identity == legacy.identity && !report.repairAllowed,
                  "a stale DiskPilot export blocks maintenance even when the native mount is readable")
            check(report.title.contains("DiskPilot") && report.detail.contains("No NTFS errors") &&
                  !report.detail.contains("Device not configured") && !report.detail.contains("S.M.A.R.T.") &&
                  report.recommendation.contains("DiskPilot") && !report.recommendation.contains("chkdsk"),
                  "connection guidance takes priority over cached hardware findings and Windows repair")
            for text in ["I/O error", "The volume was found corrupt", "OK"] {
                let outcome = maintenanceOutcome(legacy, result: CommandResult(code: text == "OK" ? 0 : 1, text: text))
                check(outcome.kind == .blocked && outcome.title == report.title,
                      "a stale command result cannot override the connection conflict: " + text)
            }
            legacy.fs = "exfat"
            check(!repairSupported(legacy), "a filesystem hint cannot authorize repair over a legacy export")
            legacy.fs = ""
            check(overview(legacy, info: [:]).title == report.title, "a conflict takes priority over generic diagnosis")
            var guarded = MaintenanceEnvironment(
                validate: { _ in fatalError("known conflict must not inspect the disk") },
                info: { _ in fatalError("unexpected hardware probe") },
                volumeInfo: { _ in fatalError("unexpected filesystem probe") },
                command: { _, _, _ in fatalError("unexpected command") },
                makeLog: { _ in fatalError("unexpected operation log") }
            )
            for repair in [false, true] {
                let stopped = maintainVolume(legacy, repair: repair, environment: guarded) { _ in }
                check(stopped.kind == .blocked && stopped.title == report.title, "known conflict blocks all probes")
            }
            guarded.validate = { _ in legacy }
            let discovered = maintainVolume(volume, repair: false, environment: guarded) { _ in }
            check(discovered.kind == .blocked && discovered.title == report.title,
                  "a conflict detected on revalidation blocks probes before filesystem enrichment")
            var unknown = legacy
            unknown.diskPilotExport = false
            var lookedUp = false
            guarded.validate = { _ in lookedUp ? legacy : unknown }
            guarded.volumeInfo = { _ in lookedUp = true; return ["FilesystemType": "exfat"] }
            let acquired = maintainVolume(unknown, repair: false, environment: guarded) { _ in }
            check(acquired.kind == .blocked && acquired.title == report.title,
                  "a conflict first observed after filesystem discovery stops the hardware probe")
            var bridge = other
            bridge.mount = "/Volumes/MountBridge-" + bridge.uuid
            bridge.accessKnown = true
            let activeLabel = L("maintenance.ntfs.bridge", "MountBridge NTFS write access active")
            check(!overview(bridge, info: [:]).detail.contains(activeLabel),
                  "a read-only bridge never advertises write access")
            bridge.readOnly = false
            check(overview(bridge, info: [:]).detail.contains(activeLabel),
                  "a verified writable bridge can advertise its access mode")
        }
        other = volume; other.internalDisk = true; check(!repairSupported(other), "internal disks excluded")
        other = volume; other.locked = true; check(!repairSupported(other), "locked disks excluded")
        check(overview(volume, info: ["SMARTStatus": "Failing"]).kind == .hardwareRisk, "SMART failure routes to data rescue")
        L10n.withLanguage(.ru) {
            let ruFailing = overview(volume, info: ["SMARTStatus": "Failing"])
            let ruFailed = overview(volume, info: ["SMARTStatus": "Failed"])
            check(
                ruFailing.kind == .hardwareRisk && !ruFailing.detail.contains("Failing"),
                "SMART Failing status is localized in Russian without raw English leak"
            )
            check(
                ruFailed.kind == .hardwareRisk && !ruFailed.detail.contains("Failed"),
                "SMART Failed status is localized in Russian without raw English leak"
            )
            check(
                localizedSMARTStatus("Not Supported") != "Not Supported",
                "SMART Not Supported status localizes cleanly to Russian"
            )
        }
        check(overview(volume, info: [:]).kind == .overview && overview(volume, info: [:]).detail.contains("unavailable"), "missing SMART never implies healthy hardware (EN)")
        L10n.withLanguage(.ru) {
            check(overview(volume, info: [:]).detail.contains("недоступен"), "missing SMART localizes cleanly to Russian")
        }

        check(maintenanceOutcome(volume, result: CommandResult(code: 1, text: "Resource busy")).kind == .blocked, "busy is not filesystem corruption")
        let busyUnmountRepair = maintenanceOutcome(volume, result: CommandResult(code: 1, text: "Error: -69673: Unable to unmount volume for repair"))
        check(busyUnmountRepair.kind == .blocked && !busyUnmountRepair.repairAllowed, "diskutil -69673 unable to unmount for repair classifies as blocked")
        let readOnlyFS = maintenanceOutcome(volume, result: CommandResult(code: 1, text: "fsck_exfat: Read-only file system"))
        check(readOnlyFS.kind == .blocked && !readOnlyFS.repairAllowed, "read-only file system error classifies as blocked")
        let roOverview = overview(volume, info: ["WritableMedia": false])
        check(roOverview.mediaReadOnly == true && roOverview.detail.contains("write-protected"), "write-protected media surfaced in overview")
        check(maintenanceOutcome(volume, result: CommandResult(code: 1, text: "I/O error")).kind == .hardwareRisk, "I/O errors prevent repair recommendation")
        check(maintenanceOutcome(volume, result: CommandResult(code: 0, text: "I/O error")).kind == .hardwareRisk, "I/O diagnostics override successful exit status")

        let damage = maintenanceOutcome(volume, result: CommandResult(code: 1, text: "The volume was found corrupt and needs to be repaired"))
        check(damage.repairAllowed, "confirmed corruption enables explicit repair")
        let exfat203 = maintenanceOutcome(
            volume,
            result: CommandResult(code: 1, text: "File system check exit code is 203.\nError: -69845: File system verify or repair failed")
        )
        check(exfat203.kind == .needsRepair && exfat203.repairAllowed, "ExFAT exit 203 with -69845 classifies as needsRepair")
        let apfsIncomplete = maintenanceOutcome(
            volume,
            result: CommandResult(code: 1, text: "The volume /dev/rdisk12s1 with UUID 1234 could not be verified completely.")
        )
        check(apfsIncomplete.kind == .needsRepair && apfsIncomplete.repairAllowed, "APFS 'could not be verified completely' classifies as needsRepair")
        let ownerCorrupt = maintenanceOutcome(volume, result: CommandResult(code: 1, text: "Checking ownership metadata\nThe volume was found corrupt and needs to be repaired"))
        check(ownerCorrupt.kind == .needsRepair && ownerCorrupt.repairAllowed, "fsck corruption mentioning ownership still allows repair")
        check(!maintenanceOutcome(volume, result: CommandResult(code: 1, text: "unknown failure")).repairAllowed, "unknown failure never authorizes repair")
        var stale = damage; stale.date = Date(timeIntervalSinceNow: -601)
        check(!stale.repairAllowed, "repair approval expires")

        var commands: [[String]] = []
        var validationCount = 0
        var env = MaintenanceEnvironment(
            validate: { _ in validationCount += 1; return volume },
            info: { _ in ["WritableMedia": true] },
            command: { args, _, _ in commands.append(args); return CommandResult(code: 0, text: "OK") },
            makeLog: { URL(fileURLWithPath: "/tmp/test-only-" + $0) }
        )
        _ = maintainVolume(volume, repair: true, approval: damage, acknowledged: false, environment: env) { _ in }
        check(commands.isEmpty, "repair cannot run without risk acknowledgement")
        _ = maintainVolume(volume, repair: true, approval: stale, acknowledged: true, environment: env) { _ in }
        check(commands.isEmpty, "expired verification blocks repair")
        var wrong = damage; wrong.identity = "replacement"
        _ = maintainVolume(volume, repair: true, approval: wrong, acknowledged: true, environment: env) { _ in }
        check(commands.isEmpty, "approval is bound to exact volume identity")

        do {
            var conflicting = volume
            conflicting.diskPilotExport = true
            var scenario = env
            var reads = 0
            scenario.validate = { _ in
                reads += 1
                return reads == 1 ? volume : conflicting
            }
            let stopped = maintainVolume(volume, repair: true, approval: damage, acknowledged: true, environment: scenario) { _ in }
            check(stopped.kind == .blocked && stopped.title.contains("DiskPilot") && commands.isEmpty,
                  "a conflict discovered after hardware lookup blocks even a freshly approved repair")
            scenario.validate = { _ in commands.isEmpty ? volume : conflicting }
            let interrupted = maintainVolume(volume, repair: true, approval: damage, acknowledged: true, environment: scenario) { _ in }
            check(interrupted.kind == .blocked && !interrupted.repairAllowed && interrupted.logPath != nil
                  && commands == [["repairVolume", volume.id]],
                  "acquisition during repair prevents follow-up commands and preserves the operation log")
            commands = []
        }

        let repaired = maintainVolume(volume, repair: true, approval: damage, acknowledged: true, environment: env) { _ in }
        check(repaired.kind == .repaired && commands == [["repairVolume", "disk12s1"], ["verifyVolume", "disk12s1"]], "repair requires separate successful post-repair verification")
        commands = []
        env.command = { args, _, _ in commands.append(args); return CommandResult(code: args[0] == "repairVolume" ? 0 : 1, text: "corrupt") }
        check(maintainVolume(volume, repair: true, approval: damage, acknowledged: true, environment: env) { _ in }.kind == .needsRepair, "failed post-repair check never claims repaired")
        commands = []; env.info = { _ in ["WritableMedia": false] }
        _ = maintainVolume(volume, repair: true, approval: damage, acknowledged: true, environment: env) { _ in }
        check(commands.isEmpty, "hardware write protection prevents repair")
        env.command = { args, _, _ in commands.append(args); return CommandResult(code: 1, text: "The volume was found corrupt and needs to be repaired") }
        let roVerifyDamage = maintainVolume(volume, repair: false, environment: env) { _ in }
        check(roVerifyDamage.kind == .needsRepair && roVerifyDamage.mediaReadOnly == true && !roVerifyDamage.repairAllowed, "corrupt verify on write-protected media disables repair cleanly")
        commands = []; env.info = { _ in ["SMARTStatus": "Failing"] }
        _ = maintainVolume(volume, repair: true, approval: damage, acknowledged: true, environment: env) { _ in }
        check(commands.isEmpty, "fresh SMART failure prevents authorized repair")
        env.info = { _ in ["WritableMedia": true] }; validationCount = 0; env.validate = { _ in validationCount += 1; return validationCount == 1 ? volume : nil }
        _ = maintainVolume(volume, repair: false, environment: env) { _ in }
        check(commands.isEmpty, "replacement before command stops verification")

        // Rescue default ditto flags omit --acl so foreign deny-delete ACLs cannot lock rescued files
        check(rescueDittoFlags == ["-X", "--rsrc", "--extattr"] && !rescueDittoFlags.contains("--acl"), "rescue ditto flags omit --acl by default")

        let mounts: [MountedFilesystem] = [
            MountedFilesystem(path: "/", source: "/dev/disk3s1", kind: "apfs", writable: true),
            MountedFilesystem(path: "/Volumes/Source", source: "/dev/disk12s1", kind: "exfat", writable: true),
            MountedFilesystem(path: "/Volumes/Sibling", source: "/dev/disk12s2", kind: "exfat", writable: true),
            MountedFilesystem(path: "/Volumes/Other", source: "/dev/disk14s1", kind: "exfat", writable: true),
        ]
        let inventory = Inventory(
            volumes: [volume],
            wholes: ["disk12", "disk14"],
            error: nil,
            mountsByWhole: ["disk12": ["/Volumes/Source", "/Volumes/Sibling"], "disk14": ["/Volumes/Other"]]
        )
        func allowed(_ path: String) -> Bool {
            rescueDestinationAllowed(URL(fileURLWithPath: path), source: volume, inventory: inventory, records: mounts, internalDevice: { $0 == "disk3s1" })
        }
        check(!allowed("/Volumes/Source/save") && !allowed("/Volumes/Sibling/save"), "rescue rejects source and sibling partitions")
        check(allowed("/Users/test/save") && allowed("/Volumes/Other/save"), "rescue accepts Mac and another physical disk")

        let otherNTFS = Volume(["DeviceIdentifier": "disk14s2", "VolumeName": "MountBridgeData", "FilesystemType": "ntfs", "Internal": false, "MountPoint": "/Volumes/MountBridge-OTHER-UUID", "WritableVolume": true, "MountAccessKnown": true, "VolumeUUID": "OTHER-UUID", "DeviceTreePath": "USB2", "MediaSession": "2"], whole: "disk14")
        let sameNTFS = Volume(["DeviceIdentifier": "disk12s2", "VolumeName": "SameNTFS", "FilesystemType": "ntfs", "Internal": false, "MountPoint": "/Volumes/MountBridge-SAME-UUID", "WritableVolume": true, "MountAccessKnown": true, "VolumeUUID": "SAME-UUID", "DeviceTreePath": "USB1", "MediaSession": "1"], whole: "disk12")
        let ntfsMounts = mounts + [
            MountedFilesystem(path: "/Volumes/MountBridge-OTHER-UUID", source: "127.0.0.1:/MountBridge-OTHER-UUID", kind: "nfs", writable: true),
            MountedFilesystem(path: "/Volumes/MountBridge-SAME-UUID", source: "127.0.0.1:/MountBridge-SAME-UUID", kind: "nfs", writable: true),
            MountedFilesystem(path: "/Volumes/MountBridge-REMOTE", source: "192.168.1.9:/MountBridge-REMOTE", kind: "nfs", writable: true),
        ]
        let ntfsInventory = Inventory(volumes: [volume, otherNTFS, sameNTFS], wholes: ["disk12", "disk14"], error: nil, mountsByWhole: inventory.mountsByWhole)
        check(rescueDestinationAllowed(URL(fileURLWithPath: "/Volumes/MountBridge-OTHER-UUID/save"), source: volume, inventory: ntfsInventory, records: ntfsMounts, internalDevice: { $0 == "disk3s1" }), "rescue accepts another physical NTFS disk mounted by MountBridge")
        check(!rescueDestinationAllowed(URL(fileURLWithPath: "/Volumes/MountBridge-SAME-UUID/save"), source: volume, inventory: ntfsInventory, records: ntfsMounts, internalDevice: { $0 == "disk3s1" }), "rescue rejects MountBridge NTFS sibling on the same physical disk")
        check(!rescueDestinationAllowed(URL(fileURLWithPath: "/Volumes/MountBridge-REMOTE/save"), source: volume, inventory: ntfsInventory, records: ntfsMounts, internalDevice: { $0 == "disk3s1" }), "rescue rejects remote NFS masquerading as MountBridge")

        // macOS 14/15/26 LiveFS (lifs) external ExFAT/FAT32 rescue destinations
        let lifsBackupVol = Volume(
            ["DeviceIdentifier": "disk14s1", "VolumeName": "Backup", "FilesystemType": "exfat", "Internal": false, "MountPoint": "/Volumes/Backup", "WritableVolume": true, "MountAccessKnown": true, "VolumeUUID": "LIFS-14", "DeviceTreePath": "USB2", "MediaSession": "14"],
            whole: "disk14"
        )
        let lifsUSBVol = Volume(
            ["DeviceIdentifier": "disk15s1", "VolumeName": "USB", "FilesystemType": "msdos", "Internal": false, "MountPoint": "/Volumes/USB", "WritableVolume": true, "MountAccessKnown": true, "VolumeUUID": "LIFS-15", "DeviceTreePath": "USB3", "MediaSession": "15"],
            whole: "disk15"
        )
        let lifsMounts = mounts + [
            MountedFilesystem(path: "/Volumes/Backup", source: "exfat://disk14s1/Backup", kind: "lifs", writable: true),
            MountedFilesystem(path: "/Volumes/USB", source: "fat://disk15s1/USB", kind: "lifs", writable: true),
            MountedFilesystem(path: "/Volumes/SameLIFS", source: "exfat://disk12s2/SameLIFS", kind: "lifs", writable: true),
            MountedFilesystem(path: "/Volumes/ReadOnlyLIFS", source: "exfat://disk16s1/RO", kind: "lifs", writable: false),
        ]
        let lifsInventory = Inventory(
            volumes: [volume, lifsBackupVol, lifsUSBVol],
            wholes: ["disk12", "disk14", "disk15"],
            error: nil,
            mountsByWhole: ["disk12": ["/Volumes/Source", "/Volumes/Sibling", "/Volumes/SameLIFS"], "disk14": ["/Volumes/Backup"]]
        )
        check(
            rescueDestinationAllowed(URL(fileURLWithPath: "/Volumes/Backup/save"), source: volume, inventory: lifsInventory, records: lifsMounts, internalDevice: { $0 == "disk3s1" }),
            "rescue accepts LiveFS exfat://disk14s1/Backup destination"
        )
        check(
            rescueDestinationAllowed(URL(fileURLWithPath: "/Volumes/USB/save"), source: volume, inventory: lifsInventory, records: lifsMounts, internalDevice: { $0 == "disk3s1" }),
            "rescue accepts LiveFS fat://disk15s1/USB destination via inventory.volumes fallback"
        )
        check(
            !rescueDestinationAllowed(URL(fileURLWithPath: "/Volumes/SameLIFS/save"), source: volume, inventory: lifsInventory, records: lifsMounts, internalDevice: { $0 == "disk3s1" }),
            "rescue rejects LiveFS sibling on source physical disk"
        )
        check(
            !rescueDestinationAllowed(URL(fileURLWithPath: "/Volumes/ReadOnlyLIFS/save"), source: volume, inventory: lifsInventory, records: lifsMounts, internalDevice: { $0 == "disk3s1" }),
            "rescue rejects read-only LiveFS destination"
        )

        let sealed = [MountedFilesystem(path: "/", source: "/dev/disk3s1s1", kind: "apfs", writable: false)]
        let data = MountedFilesystem(path: "/System/Volumes/Data", source: "/dev/disk3s5", kind: "apfs", writable: true)
        check(rescueDestinationAllowed(URL(fileURLWithPath: "/Users/test"), source: volume, inventory: inventory, records: sealed, resolvedMount: data, internalDevice: { $0 == "disk3s5" }), "APFS firmlink destination uses actual writable data volume")
        check(!pathInside("/Volumes/HDD10/x", root: "/Volumes/HDD1"), "path boundaries prevent similarly named volume confusion")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MountBridge-Maintenance-Test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        // Atomic O_EXCL|O_NOFOLLOW log creation refuses pre-existing files and symlinks
        let victimLog = root.appendingPathComponent("victim.txt")
        try Data("original".utf8).write(to: victimLog)
        let symlinkLog = root.appendingPathComponent("symlink.log")
        try FileManager.default.createSymbolicLink(at: symlinkLog, withDestinationURL: victimLog)
        let symRes = maintenanceCommand("/bin/echo", ["pwned"], log: symlinkLog) { _ in }
        let victimAfter = try Data(contentsOf: victimLog)
        check(symRes.code == -1 && victimAfter == Data("original".utf8), "maintenanceCommand atomic O_EXCL|O_NOFOLLOW refuses symlink log targets")

        let freshLog = root.appendingPathComponent("fresh.log")
        let okCmd = maintenanceCommand("/bin/echo", ["hello-log"], log: freshLog) { _ in }
        var logStat = stat()
        check(okCmd.code == 0 && okCmd.text.contains("hello-log") && lstat(freshLog.path, &logStat) == 0 && (logStat.st_mode & 0o777) == 0o600, "maintenanceCommand creates 0600 log atomically")

        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let file = source.appendingPathComponent("важное.txt")
        try Data("intact".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("outside-link"), withDestinationURL: destination)
        check(!selectedRescueSource(source.appendingPathComponent("outside-link"), mount: source.path), "top-level symlinks cannot redirect rescue")

        var fixture = volume
        fixture.mount = source.path
        var rescueEnv = RescueEnvironment(validate: { _ in fixture }, destinationAllowed: { _, _ in true })
        let token = EjectCancellation()
        let saved = rescueFiles([source], from: fixture, to: destination, cancellation: token, environment: rescueEnv) { _ in }
        check(saved.completed == 1 && saved.failed == 0, "actual ditto rescue completes on disposable directory")
        let copied = saved.folder!.appendingPathComponent("001/source/важное.txt")
        let payload = try Data(contentsOf: copied)
        check(payload == Data("intact".utf8), "rescued payload matches source")
        let link = saved.folder!.appendingPathComponent("001/source/outside-link")
        check((try FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == destination.path, "nested symlink preserved without copying its target")

        token.cancel()
        check(rescueFiles([file], from: fixture, to: destination, cancellation: token, environment: rescueEnv) { _ in }.folder == nil, "cancel before rescue makes no destination folder")
        rescueEnv.copy = { _, _, _, _, _ in CommandResult(code: 1, text: "read failed") }
        let partial = rescueFiles([file], from: fixture, to: destination, cancellation: EjectCancellation(), environment: rescueEnv) { _ in }
        check(partial.completed == 0 && partial.failed == 1 && partial.folder != nil, "copy failure preserves partial result and reports failure")
        check(FileManager.default.fileExists(atPath: partial.folder!.appendingPathComponent("REPORT.txt").path), "partial rescue writes an explicit report")

        // Single symlink skipped while sibling readable file succeeds
        let outsideLink = source.appendingPathComponent("outside-link")
        let mixedEnv = RescueEnvironment(validate: { _ in fixture }, destinationAllowed: { _, _ in true })
        let mixed = rescueFiles([file, outsideLink], from: fixture, to: destination, cancellation: EjectCancellation(), environment: mixedEnv) { _ in }
        let mixedCopied = mixed.folder?.appendingPathComponent("001/важное.txt")
        let mixedReport = mixed.folder.flatMap { try? String(contentsOf: $0.appendingPathComponent("REPORT.txt"), encoding: .utf8) } ?? ""
        check(
            mixed.completed == 1
                && mixed.failed == 1
                && mixedCopied.map({ FileManager.default.fileExists(atPath: $0.path) }) == true
                && mixedReport.contains("outside-link")
                && mixed.message.contains("outside-link")
                && !mixed.message.contains("(symlink/special)"),
            "single symlink skipped while sibling readable file succeeds and uses localized symlink description"
        )
        L10n.withLanguage(.ru) {
            let ruMixed = rescueFiles([file, outsideLink], from: fixture, to: destination, cancellation: EjectCancellation(), environment: mixedEnv) { _ in }
            check(
                ruMixed.completed == 1
                    && ruMixed.failed == 1
                    && !ruMixed.message.contains("symlink/special")
                    && !ruMixed.message.contains("symbolic link"),
                "skipped symlink error localizes cleanly to Russian without English leak"
            )
        }

        // All-symlink selection still rejects before creating folder
        let onlySymlink = rescueFiles([outsideLink], from: fixture, to: destination, cancellation: EjectCancellation(), environment: mixedEnv) { _ in }
        check(onlySymlink.completed == 0 && onlySymlink.folder == nil, "zero valid readable items rejects rescue cleanly")

        // Nested parent + child selections deduplicated so dying drive is read once
        var dedupCopies = 0
        var dedupEnv = RescueEnvironment(validate: { _ in fixture }, destinationAllowed: { _, _ in true })
        dedupEnv.copy = { _, _, _, _, _ in
            dedupCopies += 1
            return CommandResult(code: 0, text: "")
        }
        check(deduplicateRescueSelections([file, source]) == [source], "deduplicateRescueSelections keeps only parent directory regardless of order")
        let dedupRes = rescueFiles([file, source], from: fixture, to: destination, cancellation: EjectCancellation(), environment: dedupEnv) { _ in }
        check(dedupCopies == 1 && dedupRes.completed == 1 && dedupRes.failed == 0, "nested parent+child selection only copies once")

        // ENOSPC fast-abort stops loop immediately on disk full
        let file2 = source.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: file2)
        var enospcCopies = 0
        var enospcEnv = RescueEnvironment(validate: { _ in fixture }, destinationAllowed: { _, _ in true })
        enospcEnv.copy = { _, _, _, _, _ in
            enospcCopies += 1
            return CommandResult(code: 1, text: "ditto: No space left on device")
        }
        let enospcRes = rescueFiles([file, file2], from: fixture, to: destination, cancellation: EjectCancellation(), environment: enospcEnv) { _ in }
        check(
            enospcCopies == 1 && enospcRes.completed == 0 && enospcRes.failed == 2 && enospcRes.message.contains("No space left on device"),
            "ENOSPC fast-aborts remaining rescue items immediately"
        )

        // 1.1.2: Read-only verifyVolume is safely cancellable; repairVolume remains strictly uninterruptible
        do {
            var verifySawCancelToken = false
            var repairSawCancelToken: Bool? = nil
            let cancelVerify = EjectCancellation()
            let cancelEnv = MaintenanceEnvironment(
                validate: { _ in volume },
                info: { _ in ["WritableMedia": true] },
                cancellableCommand: { args, _, cancel, _ in
                    if args.first == "verifyVolume" {
                        verifySawCancelToken = (cancel != nil)
                        cancel?.cancel()
                        return CommandResult(code: -15, text: "")
                    }
                    repairSawCancelToken = (cancel != nil)
                    return CommandResult(code: 0, text: "OK")
                },
                makeLog: { URL(fileURLWithPath: "/tmp/test-only-" + $0) }
            )
            let stoppedVerify = maintainVolume(
                volume,
                repair: false,
                cancellation: cancelVerify,
                environment: cancelEnv
            ) { _ in }
            check(
                verifySawCancelToken
                    && stoppedVerify.kind == .overview
                    && stoppedVerify.cancelled == true
                    && !stoppedVerify.repairAllowed,
                "read-only verifyVolume receives cancellation token and returns calm non-repairable stopped report"
            )

            let preCancelledForRepair = EjectCancellation()
            preCancelledForRepair.cancel()
            var postVerifySawCancelToken: Bool? = nil
            let repairEnv = MaintenanceEnvironment(
                validate: { _ in volume },
                info: { _ in ["WritableMedia": true] },
                cancellableCommand: { args, _, cancel, _ in
                    if args.first == "repairVolume" {
                        repairSawCancelToken = (cancel != nil)
                    } else if args.first == "verifyVolume" {
                        postVerifySawCancelToken = (cancel != nil)
                    }
                    return CommandResult(code: 0, text: "OK")
                },
                makeLog: { URL(fileURLWithPath: "/tmp/test-only-" + $0) }
            )
            let repairResult = maintainVolume(
                volume,
                repair: true,
                approval: damage,
                acknowledged: true,
                cancellation: preCancelledForRepair,
                environment: repairEnv
            ) { _ in }
            check(
                repairResult.kind == .repaired
                    && repairSawCancelToken == false
                    && postVerifySawCancelToken == false,
                "repairVolume and post-repair verification ignore cancellation tokens and remain strictly uninterruptible"
            )

            // Real maintenanceCommand cancellation stops read-only subprocess promptly
            let sleepLog = FileManager.default.temporaryDirectory
                .appendingPathComponent("MountBridge-CancelTest-\(UUID().uuidString).log")
            defer { try? FileManager.default.removeItem(at: sleepLog) }
            let cmdCancel = EjectCancellation()
            let cmdStart = ProcessInfo.processInfo.systemUptime
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                cmdCancel.cancel()
            }
            var sawStoppingProgress = false
            _ = maintenanceCommand("/bin/sleep", ["30"], log: sleepLog, cancel: cmdCancel) { msg in
                if msg.contains("Stopping") { sawStoppingProgress = true }
            }
            let cmdElapsed = ProcessInfo.processInfo.systemUptime - cmdStart
            check(cmdElapsed < 2.5 && sawStoppingProgress,
                  "maintenanceCommand cancels read-only subprocess promptly (\(String(format: "%.2fs", cmdElapsed)))")
        }

        print("\(n) maintenance and rescue tests passed")
    }
}
