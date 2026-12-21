// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import Security

@main struct NTFSTests {
    static func main() throws {
        let savedLanguage = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLanguage }
        L10n.overrideLanguage = .en

        var n = 0
        func check(_ value: Bool, _ text: String) {
            precondition(value, text)
            n += 1
            print("PASS: " + text)
        }

        let valid = Volume(
            [
                "DeviceIdentifier": "disk12s1",
                "FilesystemType": "ntfs",
                "Internal": false,
                "VolumeUUID": "ABCD",
                "MediaSession": "100",
                "DeviceTreePath": "usb1",
            ],
            whole: "disk12"
        )
        check(validNTFSTarget(valid), "external NTFS target accepted")
        do {
            var v = valid
            v.uuid = UUID().uuidString
            v.size = 50_000_000
            let args = ["--ntfs-mount", v.id, v.uuid, v.mediaSession]
            let release = ["--ntfs-unmount"] + args.dropFirst()
            let ready = Reply(ok: true, message: "ok", backendKind: NTFSBackendKind.localNFS)
            var calls = [String]()
            func attempt(_ argv: [String], _ volumes: [Volume], service: Reply? = nil) -> Bool {
                ntfsCommand(argv, inventory: { Inventory(volumes: volumes, wholes: [valid.whole]) },
                    status: { service ?? ready },
                    mount: { calls.append("mount " + $0.identity); return ready },
                    unmount: { calls.append("unmount " + $0.identity); return ready }).ok
            }
            check(!attempt([args[0], args[1]], [v]), "CLI requires UUID and attachment session")
            check(!attempt(args + ["--force"], [v]), "CLI rejects extra flags")
            check(!attempt(args, [v,v]), "CLI refuses duplicate UUID")
            check(!attempt(args, [v], service: Reply(ok: false, message: "offline")), "CLI checks service before handoff")
            check(!attempt(release, [v]), "CLI refuses unowned mounts")
            var changed = v
            changed.mediaSession = "101"
            check(!attempt(args, [changed]), "CLI rejects stale media sessions")
            changed = v
            changed.internalDisk = true
            check(!attempt(args, [changed]), "CLI rejects internal disks")
            changed = v
            changed.diskPilotExport = true
            check(!attempt(args, [changed]), "CLI refuses DiskPilot exports")
            v.mount = "/Volumes/Example"
            check(!attempt(args, [v]) && calls.isEmpty, "CLI has not issued a disk command on refusal")
            v.readOnly = true
            v.accessKnown = true
            check(attempt(args, [v]), "CLI hands off a system read-only attachment")
            v.mount = "/Volumes/MountBridge-" + v.uuid
            check(attempt(release, [v]) && calls == ["mount " + v.identity, "unmount " + v.identity],
                  "CLI drains only the selected attachment")
            let noUUID = ["--ntfs-mount", v.id, "-", v.mediaSession]
            check(!attempt(noUUID, [v]), "dash cannot stand in for a real UUID")
            v.uuid = ""
            v.mount = "/Volumes/Test"
            check(!attempt(noUUID, [v]), "no UUID fallback for an ambiguous partition map")
            v.partitionScheme = "FDisk_partition_scheme"
            changed = v
            changed.mediaSession = "102"
            check(!attempt(noUUID, [changed]), "CLI rejects renumbered MBR session")
            changed.mediaSession = v.mediaSession
            changed.id = "disk12s2"
            check(!attempt(noUUID, [changed]), "CLI rejects another MBR partition")
            check(attempt(noUUID, [v, changed]), "CLI accepts just the selected MBR session")
            v.mount = "/Volumes/MountBridge-session-" + v.mediaSession + "-" + v.id
            check(attempt(["--ntfs-unmount"] + noUUID.dropFirst(), [v]), "CLI drains its own MBR mount")
            check(calls.suffix(2) == ["mount " + v.identity, "unmount " + v.identity] && calls.count == 4,
                  "only the exact MBR attachment reached the driver")
        }
        do {
            var legacy = valid
            let previous = MountedFilesystem(path: "/Volumes/DiskPilot-ABCD", source: "127.0.0.1:/DiskPilot-ABCD", kind: "nfs", writable: true)
            legacy.diskPilotExport = hasDiskPilotExport(legacy, mounted: [previous])
            check(legacy.hasLegacyExport && !legacy.canMount && legacy.mount.isEmpty && legacy.accessLabel == "DiskPilot", "legacy export is visible but never adopted")
            var queue = AutoMountQueue()
            queue.observe([legacy], writerReady: true, suppressed: [], now: 1)
            check(queue.next([legacy], excluding: [], now: 2) == nil, "skip legacy export during automount")
            var legacyReadOnly = legacy
            legacyReadOnly.readOnly = true
            legacyReadOnly.accessKnown = true
            legacyReadOnly.mount = "/Volumes/Example"
            check(!legacyReadOnly.canMount && legacyReadOnly.accessLabel.contains("DiskPilot"), "native read-only path preserved during legacy conflict")
            let fakeInventory = Inventory(volumes: [legacyReadOnly], wholes: [legacyReadOnly.whole])
            let ejectResult = executeEjectCommand(legacyReadOnly, timeout: 1, cancellation: EjectCancellation(),
                readInventory: { fakeInventory }, receiptFor: { _ in fatalError("must not drain") },
                runEject: { _, _ in fatalError("must not eject") })
            check(ejectResult.code != 0 && ejectResult.text.contains("DiskPilot"), "legacy export prevents eject")
            var handoff = NTFSHandoffOperations()
            handoff.request = { _ in fatalError("must not start a writer") }
            check(!mountNTFSWithHandoff(legacyReadOnly, operations: handoff).ok, "legacy export blocks handoff")
            queue.observe([valid], writerReady: true, suppressed: [], now: 3)
            check(queue.next([valid], excluding: [], now: 4) != nil, "discovery resumes after legacy export disappears")
        }
        var d = valid; d.internalDisk = true; check(!validNTFSTarget(d), "internal NTFS refused")
        d = valid; d.uuid = ""; d.mediaSession = ""; check(!validNTFSTarget(d), "missing identity refused")

        var mbr = valid; mbr.uuid = ""; mbr.mediaSession = "4298815398"
        check(validNTFSTarget(mbr), "MBR NTFS without UUID accepted with IOMedia attachment identity")
        check(ntfsMountToken(mbr) == "session-4298815398-disk12s1", "MBR mount path is bounded and tied to attachment")
        var replaced = mbr; replaced.mediaSession = "4298815399"
        check(replaced.identity != mbr.identity && ntfsMountToken(replaced) != ntfsMountToken(mbr), "reused BSD name after reconnection has a different MBR identity")
        for bad in ["", "0", "-1", "01", "1/../x", "1\n"] {
            var invalid = mbr; invalid.mediaSession = bad
            check(!validNTFSTarget(invalid), "invalid MBR session rejected: " + String(reflecting: bad))
        }
        var wrongWhole = mbr; wrongWhole.whole = "disk1"
        check(!validNTFSTarget(wrongWhole), "partition must belong to requested physical device")

        let mbrMounted = Volume(
            [
                "DeviceIdentifier": mbr.id,
                "FilesystemType": "macfuse-local",
                "MountPoint": "/Volumes/MountBridge-" + ntfsMountToken(mbr)!,
                "VolumeUUID": "driver-generated-uuid",
                "Internal": false,
                "DeviceTreePath": mbr.devicePath,
                "MediaSession": mbr.mediaSession,
            ],
            whole: mbr.whole
        )
        check(mbrMounted.identity == mbr.identity && validNTFSTarget(mbrMounted), "MBR identity survives driver mount without accepting driver-generated UUID")

        d = valid; d.locked = true; check(!validNTFSTarget(d), "locked NTFS refused")
        d = valid; d.fs = "exfat"; check(!validNTFSTarget(d), "exFAT not routed to NTFS writer")
        d = valid; d.id = "disk1;echo bad"; check(!validNTFSTarget(d), "malformed target refused")
        d = valid; d.mount = "/"; check(!validNTFSTarget(d), "startup volume refused")
        d = valid; d.mount = "/System/Volumes/Data"; check(!validNTFSTarget(d), "system volume refused")

        check(ntfsPermissionDenied(CommandResult(code: 1, text: "Cannot read NTFS metadata: Operation not permitted")), "raw device privacy denial is distinct from filesystem corruption")
        check(!ntfsPermissionDenied(CommandResult(code: 1, text: "NTFS volume is dirty")), "dirty filesystem is not mistaken for a privacy permission")

        let options = ntfsLocalMountOptions(uid: 501)
        check(options.contains("backend=nfs") && options.contains("no_detach"), "foreground local driver requested")
        check(options.contains("norecover") && !options.contains("remove_hiberfile") && !options.contains("force"), "no automatic recovery or hibernation removal")
        check(ntfsLocalMountOptions(uid: 501, readOnly: true).hasSuffix(",ro"), "explicit read-only option")

        // Helper protocol v11 action routing & validation
        check(ntfsProtocolVersion == 11, "helper upgrade includes protocol v11 read-only blocker inspection and sliced drain")
        let statusReply = handle(Request(action: "status", device: "", identity: ""), 501)
        check(statusReply.protocolVersion == ntfsProtocolVersion && statusReply.backendKind != nil, "helper status reports protocol v11 and backendKind")
        let unsupportedReply = handle(Request(action: "destroyEverything", device: "disk12s1", identity: valid.identity), 501)
        check(!unsupportedReply.ok && unsupportedReply.code == ReplyCode.unsupported, "unknown helper action refused with structured unsupported code")

        // Protocol v11 read-only blockers action rejects invalid devices and internal disks
        let badBlockerDev = handle(Request(action: "blockers", device: "disk1;id", identity: ""), 501)
        check(!badBlockerDev.ok && badBlockerDev.code == ReplyCode.unsupported && badBlockerDev.blockers == nil, "blockers action rejects malformed device identifiers")
        let internalBlocker = handle(Request(action: "blockers", device: "disk0", identity: ""), 501)
        check(!internalBlocker.ok && internalBlocker.blockers == nil, "blockers action refuses internal disk0")

        // Reply.blockers Codable round-trip & legacy compatibility
        let sampleBlocker = BlockingProcess(
            pid: 4242, startSec: 1_700_000_000, startUsec: 500, uid: 501,
            name: "QuickTime Player", bundleID: "com.apple.QuickTimePlayerX",
            isWriting: false, isCWDOnly: false, category: .regularApp, executableOnDisk: false
        )
        let blockerReplyEncoded = try JSONEncoder().encode(Reply(ok: true, message: "", protocolVersion: ntfsProtocolVersion, code: ReplyCode.ok, blockers: [sampleBlocker]))
        let blockerReplyDecoded = try JSONDecoder().decode(Reply.self, from: blockerReplyEncoded)
        check(blockerReplyDecoded.blockers == [sampleBlocker], "Reply.blockers round-trips cleanly through Codable")
        let legacyReplyDecoded = try JSONDecoder().decode(Reply.self, from: Data(#"{"ok":true,"message":"ok"}"#.utf8))
        check(legacyReplyDecoded.blockers == nil, "legacy Reply JSON without blockers field decodes cleanly")

        // Ad-hoc peer without an authorization token requests admin auth via notStarted + protocolVersion v10
        let adhocFormatReq = Request(action: "format", device: "disk12", identity: "99", formatLabel: "Archive", formatScheme: "GPT", formatSize: 1_000_000_000, formatMediaName: "SSD", formatSession: "99")
        let adhocFormatReply = handle(
            adhocFormatReq,
            VerifiedPeer(uid: 501, isDeveloperIDSigned: false)
        )
        check(!adhocFormatReply.ok && adhocFormatReply.notStarted == true && adhocFormatReply.protocolVersion == ntfsProtocolVersion && adhocFormatReply.code == ReplyCode.notStarted, "ad-hoc peer without format token signals helper auth handshake")

        // Ad-hoc peer with an invalid/nonexistent authorization token fails closed with permissionRequired
        var badTokenReq = adhocFormatReq
        badTokenReq.formatAuthToken = String(repeating: "a", count: 64)
        let badTokenReply = handle(badTokenReq, VerifiedPeer(uid: 501, isDeveloperIDSigned: false))
        check(!badTokenReply.ok && badTokenReply.notStarted != true && badTokenReply.code == ReplyCode.permissionRequired, "ad-hoc peer with invalid format token fails closed")

        let devIDPeer = VerifiedPeer(uid: 501, isDeveloperIDSigned: true)
        let badFormatPart = handle(Request(action: "format", device: "disk12s1", identity: valid.identity), devIDPeer)
        check(!badFormatPart.ok && badFormatPart.code == ReplyCode.unsupported, "format action rejects partition device before touching disk")
        let badFormatLabel = handle(Request(action: "format", device: "disk12", identity: "99", formatLabel: "-evil", formatScheme: "GPT", formatSize: 1_000_000_000, formatMediaName: "SSD", formatSession: "99"), devIDPeer)
        check(!badFormatLabel.ok && badFormatLabel.code == ReplyCode.unsupported, "format action rejects leading-hyphen NTFS label inside helper")

        let rejected = mountNTFS(valid, uid: 501, validate: { _ in nil })
        check(!rejected.ok && driverJobs.isEmpty, "changed device never starts a driver")

        let fuse = Volume(["DeviceIdentifier": "disk12s1", "FilesystemType": "macfuse-local", "MountPoint": "/Volumes/MountBridge-130C74E8-328C-385B-8792-632F7376D581", "VolumeUUID": "replacement", "Internal": false], whole: "disk12")
        check(fuse.ntfs && fuse.uuid == "130C74E8-328C-385B-8792-632F7376D581", "mounted NTFS identity remains stable")
        let other = Volume(["DeviceIdentifier": "disk12s1", "FilesystemType": "macfuse-local", "MountPoint": "/Volumes/SSH"], whole: "disk12")
        check(!other.ntfs, "other FUSE mounts are not treated as NTFS")

        // BLOCKER #3: prepareNTFSMountPoint skips lstat on dead MountBridge NFS mount, rejects foreign mount without lstat
        let deadMountPath = "/Volumes/MountBridge-DEAD-UUID"
        let deadNFS = MountedFilesystem(path: deadMountPath, source: "127.0.0.1:/MountBridge-DEAD-UUID", kind: "nfs", writable: true)
        var lstatCalled = false
        let deadPrepared = prepareNTFSMountPoint(
            deadMountPath,
            mounted: [deadNFS],
            inspectPath: { _ in lstatCalled = true; return (true, true) }
        )
        check(deadPrepared && !lstatCalled, "prepareNTFSMountPoint skips blocking lstat on dead MountBridge NFS mount")

        let foreignMount = MountedFilesystem(path: deadMountPath, source: "192.168.1.9:/share", kind: "nfs", writable: true)
        lstatCalled = false
        let foreignPrepared = prepareNTFSMountPoint(
            deadMountPath,
            mounted: [foreignMount],
            inspectPath: { _ in lstatCalled = true; return (true, true) }
        )
        check(!foreignPrepared && !lstatCalled, "prepareNTFSMountPoint rejects foreign mount at target path without calling lstat")

        var mkdirCalled = false
        let localPrepared = prepareLocalNTFSDirectory(
            deadMountPath,
            usesLocalBridge: true,
            mounted: [deadNFS],
            makeDir: { _ in mkdirCalled = true; return -1 }
        )
        check(localPrepared && !mkdirCalled, "prepareLocalNTFSDirectory succeeds without EEXIST when dead MountBridge NFS mount is already present")

        // BLOCKER #4: NTFSLocalMount extended schema (guardPID, guardStartSec/Usec, lockPath, cacheMode) + legacy decoding
        let fullReceipt = NTFSLocalMount(
            device: "disk12s1",
            identity: valid.identity,
            path: deadMountPath,
            source: deadNFS.source,
            guardPID: 4242,
            guardStartSec: 1_700_000_000,
            guardStartUsec: 123_456,
            lockPath: "/var/run/local.mountbridge/dev-disk12s1.lock",
            cacheMode: "safe"
        )
        let encodedReceipt = try JSONEncoder().encode(fullReceipt)
        let decodedReceipt = try JSONDecoder().decode(NTFSLocalMount.self, from: encodedReceipt)
        check(decodedReceipt == fullReceipt, "NTFSLocalMount encodes and decodes guardPID, start time, lockPath, and cacheMode")
        let legacyReceiptData = Data(#"{"device":"disk12s1","identity":"id","path":"/Volumes/MountBridge-A","source":"127.0.0.1:/MountBridge-A"}"#.utf8)
        let legacyReceipt = try JSONDecoder().decode(NTFSLocalMount.self, from: legacyReceiptData)
        check(legacyReceipt.device == "disk12s1" && legacyReceipt.guardPID == nil && legacyReceipt.lockPath == nil, "NTFSLocalMount decodes legacy receipts cleanly")

        // isGuardAlive checks: (a) active driver job, (b) flock on lock file, (c) guardPID + start time
        check(isGuardAlive(device: "disk12s1", receipt: fullReceipt, jobRunning: { true }, lockHeld: { _ in false }, pidStartTime: { _ in nil }), "isGuardAlive returns true when driver job is running")
        check(isGuardAlive(device: "disk12s1", receipt: fullReceipt, jobRunning: { false }, lockHeld: { $0 == fullReceipt.lockPath }, pidStartTime: { _ in nil }), "isGuardAlive returns true when dev-<bsd>.lock flock is held")
        check(isGuardAlive(device: "disk12s1", receipt: fullReceipt, jobRunning: { false }, lockHeld: { _ in false }, pidStartTime: { _ in (1_700_000_000, 123_456) }), "isGuardAlive returns true when guardPID start time matches")
        check(!isGuardAlive(device: "disk12s1", receipt: fullReceipt, jobRunning: { false }, lockHeld: { _ in false }, pidStartTime: { _ in (1_700_000_999, 0) }), "isGuardAlive returns false when PID was reused with a different start time")

        // Real flock test + processStartTime + atomic 0644 writeAtomically
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("MountBridge-NTFSTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        do {
            let operations = tmpDir.appendingPathComponent("operations.lock").path
            let installer = tmpDir.appendingPathComponent("setup.lock").path
            func attempt(_ action: String = "mount", work: () -> Void = {}) -> Reply {
                withNTFSOperationLock(action, directory: tmpDir.path, installer: installer, owner: getuid()) {
                    work()
                    return Reply(ok: true, message: "test")
                }
            }
            check(chmod(tmpDir.path, 0o700) == 0, "verified test runtime permissions")
            let concurrent = attempt {
                let fd = Darwin.open(operations, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                defer { close(fd) }
                check(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK,
                      "installer cannot take an exclusive lock during a helper request")
                check(attempt("unmount").ok, "shared operation locks allow requests on independent drives")
            }
            check(concurrent.ok, "helper releases shared operation lock after a request")
            let exclusive = Darwin.open(operations, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            check(exclusive >= 0 && flock(exclusive, LOCK_EX | LOCK_NB) == 0 && !attempt().ok,
                  "active exclusive installer probe blocks a new operation")
            close(exclusive)
            check(mkdir(installer, 0o700) == 0 && attempt("status").ok && attempt("blockers").ok, "read-only status and blockers remain available during setup")
            for action in ["mount", "unmount", "format", "pruneUndo"] {
                check(attempt(action, work: { fatalError("setup admitted a disk operation") }).code == ReplyCode.busy,
                      "setup blocks " + action)
            }
            check(rmdir(installer) == 0 && attempt().ok, "helper resumes after installer cleanup")
            check(chmod(operations, 0o666) == 0 && !attempt().ok, "helper refuses writable lock files")
            check(unlink(operations) == 0 && symlink(installer, operations) == 0 && !attempt().ok,
                  "helper never follows a symbolic link for the operation lock")
        }

        let lockFile = tmpDir.appendingPathComponent("dev-disk12s1.lock").path
        let lockFD = Darwin.open(lockFile, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        check(lockFD >= 0, "created test device lock file")
        defer { close(lockFD) }
        check(!isDeviceLockHeld(at: lockFile, requireRootOwned: false), "unlocked dev lock reports not held")
        check(flock(lockFD, LOCK_EX | LOCK_NB) == 0, "acquired exclusive flock on test device lock")
        check(isDeviceLockHeld(at: lockFile, requireRootOwned: false), "exclusively locked dev lock reports held")
        _ = flock(lockFD, LOCK_UN)
        check(!isDeviceLockHeld(at: lockFile, requireRootOwned: false), "released dev lock reports not held")

        let selfStart = processStartTime(pid: getpid())
        check(selfStart != nil && selfStart!.sec > 0, "processStartTime returns valid PROC_PIDTBSDINFO timestamp for current process")

        let atomicFile = tmpDir.appendingPathComponent("atomic.json").path
        check(writeAtomically(data: Data("{\"ok\":true}".utf8), to: atomicFile, mode: 0o644), "writeAtomically writes destination cleanly")
        var atomicStat = stat()
        check(lstat(atomicFile, &atomicStat) == 0 && (atomicStat.st_mode & 0o777) == 0o644, "writeAtomically sets exact 0644 permissions before rename")

        // BLOCKER-1: discoverFuseTServer candidates & isTrustedRootOwnedFile LPE defense
        let defaultCandidates = discoverFuseTServerCandidates(helperDir: helperDirectory)
        check(
            defaultCandidates == [
                helperDirectory + "/bin/go-nfsv4",
                "/Library/Application Support/fuse-t/bin/go-nfsv4",
            ],
            "discoverFuseTServer searches ONLY trusted helperDirectory and /Library/Application Support/fuse-t"
        )
        check(!defaultCandidates.contains("/opt/homebrew/bin/go-nfsv4"), "discoverFuseTServer never includes /opt/homebrew/bin/go-nfsv4")
        check(!defaultCandidates.contains("/usr/local/bin/go-nfsv4"), "discoverFuseTServer never includes /usr/local/bin/go-nfsv4")
        check(isTrustedRootOwnedFile(path: "/bin/sh"), "isTrustedRootOwnedFile accepts root-owned executable with root-owned ancestors")
        check(!isTrustedRootOwnedFile(path: "/opt/homebrew/bin/go-nfsv4"), "isTrustedRootOwnedFile rejects /opt/homebrew/bin/go-nfsv4")
        check(!isTrustedRootOwnedFile(path: "/bin/../bin/sh"), "isTrustedRootOwnedFile rejects path traversal")

        let fakeBinA = tmpDir.appendingPathComponent("go-nfsv4-a").path
        let fakeBinB = tmpDir.appendingPathComponent("go-nfsv4-b").path
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: fakeBinB))
        chmod(fakeBinB, 0o755)
        check(!isTrustedRootOwnedFile(path: fakeBinB), "isTrustedRootOwnedFile rejects non-root-owned executable in temp dir")
        check(discoverFuseTServer(in: [fakeBinA, fakeBinB]) == nil, "discoverFuseTServer default validator rejects non-root executables")

        let symlinkToSh = tmpDir.appendingPathComponent("sh-link").path
        try FileManager.default.createSymbolicLink(atPath: symlinkToSh, withDestinationPath: "/bin/sh")
        check(!isTrustedRootOwnedFile(path: symlinkToSh), "isTrustedRootOwnedFile rejects symlink even when targeting /bin/sh")

        let execValidator: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
        check(discoverFuseTServer(in: [fakeBinA, fakeBinB], validator: execValidator) == fakeBinB, "discoverFuseTServer falls through to first executable candidate")
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: fakeBinA))
        chmod(fakeBinA, 0o755)
        check(discoverFuseTServer(in: [fakeBinA, fakeBinB], validator: execValidator) == fakeBinA, "discoverFuseTServer prefers higher-priority bundled path when present")
        check(discoverFuseTServer(in: [tmpDir.appendingPathComponent("missing").path], validator: execValidator) == nil, "discoverFuseTServer returns nil when missing")

        // BLOCKER-2: Honest ntfs-3g-nfs.bin verification (clean OSS build without private binary never reports fuset-system)
        let fakeHelperDir = tmpDir.appendingPathComponent("oss-helper")
        let fakeHelperBin = fakeHelperDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: fakeHelperBin, withIntermediateDirectories: true)
        let fakeWrapper = fakeHelperBin.appendingPathComponent("ntfs-3g-nfs").path
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: fakeWrapper))
        chmod(fakeWrapper, 0o755)
        check(
            !hasLocalNTFSBridge(helperDir: fakeHelperDir.path, fuseTServer: "/Library/Application Support/fuse-t/bin/go-nfsv4", runningAsRoot: false),
            "hasLocalNTFSBridge returns false when ntfs-3g-nfs.bin is absent"
        )
        check(
            detectedNTFSBackendKind(
                helperDir: fakeHelperDir.path,
                fuseTServer: "/Library/Application Support/fuse-t/bin/go-nfsv4",
                runningAsRoot: false,
                osSupportsFSKit: false
            ) == NTFSBackendKind.none,
            "detectedNTFSBackendKind returns none (never fuset-system) when ntfs-3g-nfs.bin is absent"
        )
        let fakeRealDriver = fakeHelperBin.appendingPathComponent("ntfs-3g-nfs.bin").path
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: fakeRealDriver))
        chmod(fakeRealDriver, 0o755)
        check(!hasLocalNTFSBridge(helperDir: fakeHelperDir.path, fuseTServer: "test", runningAsRoot: false),
              "driver without the guard and libraries is unavailable")
        for file in ["bin/mb-guard", "lib/libfuse-t-1.2.7.dylib", "lib/libmbcache.dylib"] {
            let component = fakeHelperDir.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: component.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: component)
            chmod(component.path, 0o755)
        }
        check(
            hasLocalNTFSBridge(helperDir: fakeHelperDir.path, fuseTServer: "/Library/Application Support/fuse-t/bin/go-nfsv4", runningAsRoot: false),
            "complete local driver payload is available"
        )
        check(
            detectedNTFSBackendKind(
                helperDir: fakeHelperDir.path,
                fuseTServer: "/Library/Application Support/fuse-t/bin/go-nfsv4",
                runningAsRoot: false,
                osSupportsFSKit: true
            ) == NTFSBackendKind.fusetSystem,
            "detectedNTFSBackendKind returns fuset-system when real ntfs-3g-nfs.bin and system go-nfsv4 exist"
        )

        let nativeServer = fakeHelperDir.appendingPathComponent("bin/mb-nfs")
        try Data().write(to: nativeServer)
        chmod(nativeServer.path, 0o755)
        check(hasLocalNTFSBridge(helperDir: fakeHelperDir.path, fuseTServer: nil, runningAsRoot: false),
              "open bridge works without a FUSE-T server")
        check(detectedNTFSBackendKind(helperDir: fakeHelperDir.path, fuseTServer: nil, runningAsRoot: false,
                                      osSupportsFSKit: false) == NTFSBackendKind.localNFS,
              "open bridge does not depend on FSKit or a developer identity")
        try FileManager.default.removeItem(at: nativeServer)

        // Verify ntfs-3g-nfs.sh fails closed (exit 127) when ntfs-3g-nfs.bin is missing and blocks untrusted FUSE_NFSSRV_PATH
        let repoWrapperPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources/NTFSCache/ntfs-3g-nfs.sh").path
        if FileManager.default.fileExists(atPath: repoWrapperPath) {
            let wrapTestDir = tmpDir.appendingPathComponent("wrap-check/bin")
            try FileManager.default.createDirectory(at: wrapTestDir, withIntermediateDirectories: true)
            let copiedWrapper = wrapTestDir.appendingPathComponent("ntfs-3g-nfs").path
            try FileManager.default.copyItem(atPath: repoWrapperPath, toPath: copiedWrapper)
            chmod(copiedWrapper, 0o755)

            let missingBinRes = run(copiedWrapper, ["/dev/null", "/tmp/m", "-o", "quiet"], timeout: 5)
            check(missingBinRes.code == 127 && missingBinRes.text.contains("NTFS driver not found"), "ntfs-3g-nfs.sh exits 127 when ntfs-3g-nfs.bin is missing")

            let probeBin = wrapTestDir.appendingPathComponent("ntfs-3g-nfs.bin").path
            try Data("#!/bin/sh\necho \"SRV=${FUSE_NFSSRV_PATH:-UNSET}\"\n".utf8).write(to: URL(fileURLWithPath: probeBin))
            chmod(probeBin, 0o755)
            let envProbe = Process()
            envProbe.executableURL = URL(fileURLWithPath: copiedWrapper)
            envProbe.arguments = ["/dev/null", "/tmp/m", "-o", "quiet"]
            envProbe.environment = [
                "PATH": "/usr/bin:/bin",
                "FUSE_NFSSRV_PATH": "/opt/homebrew/bin/go-nfsv4",
            ]
            let envPipe = Pipe()
            envProbe.standardOutput = envPipe
            envProbe.standardError = envPipe
            try envProbe.run()
            envProbe.waitUntilExit()
            let envOut = String(data: envPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            check(!envOut.contains("/opt/homebrew/bin/go-nfsv4"), "ntfs-3g-nfs.sh ignores injected /opt/homebrew/bin/go-nfsv4 FUSE_NFSSRV_PATH")
        }

        // Security C-1: Hardened root-only resolveHelperDirectory (never returns user-writable .app bundle)
        let smPayload = tmpDir.appendingPathComponent("MountBridge.app/Contents/Resources/NTFSPayload")
        let smHelperApp = smPayload.appendingPathComponent("MountBridge NTFS.app")
        let smHelperExec = smHelperApp.appendingPathComponent("Contents/MacOS/MountBridgeHelper").path
        let stagedPreflight = stagedHelperDirectory + "/bin/ntfs-preflight"
        let legacyHelperExec = helperDirectory + "/MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper"
        let legacyPreflight = helperDirectory + "/bin/ntfs-preflight"

        check(
            resolveHelperDirectory(
                executablePath: smHelperExec,
                runningAsRoot: true,
                teamID: nil,
                stagedDirectory: stagedHelperDirectory,
                isTrustedFile: { _ in true }
            ) == helperDirectory,
            "resolveHelperDirectory never returns .app bundle or staged dir for ad-hoc / non-DevID helper"
        )
        check(
            resolveHelperDirectory(
                executablePath: smHelperExec,
                runningAsRoot: false,
                teamID: "ABC1234567",
                stagedDirectory: stagedHelperDirectory,
                isTrustedFile: { _ in true }
            ) == helperDirectory,
            "resolveHelperDirectory never returns staged dir when non-root"
        )
        check(
            resolveHelperDirectory(
                executablePath: smHelperExec,
                runningAsRoot: true,
                teamID: "ABC1234567",
                stagedDirectory: smPayload.path,
                isTrustedFile: { _ in true }
            ) == helperDirectory,
            "resolveHelperDirectory rejects user-writable .app payload path even when passed as stagedDirectory"
        )
        check(
            resolveHelperDirectory(
                executablePath: smHelperExec,
                runningAsRoot: true,
                teamID: "ABC1234567",
                stagedDirectory: stagedHelperDirectory,
                isTrustedFile: { $0 == stagedPreflight }
            ) == stagedHelperDirectory,
            "resolveHelperDirectory uses root-owned stagedHelperDirectory for root Developer ID SMAppService helper"
        )
        check(
            resolveHelperDirectory(
                executablePath: legacyHelperExec,
                runningAsRoot: true,
                teamID: "ABC1234567",
                stagedDirectory: stagedHelperDirectory,
                isTrustedFile: { $0 == legacyPreflight }
            ) == helperDirectory,
            "resolveHelperDirectory preserves legacy helperDirectory when helper runs from /Library/PrivilegedHelperTools"
        )
        check(
            resolveHelperDirectory(
                executablePath: "/Applications/MountBridge.app/Contents/MacOS/MountBridge",
                runningAsRoot: false,
                teamID: "ABC1234567",
                stagedDirectory: stagedHelperDirectory,
                isTrustedFile: { _ in true }
            ) == helperDirectory,
            "resolveHelperDirectory falls back to legacy helperDirectory for main GUI app"
        )
        check(
            resolveHelperDirectory(
                executablePath: smHelperExec,
                runningAsRoot: true,
                teamID: "ABC1234567",
                stagedDirectory: stagedHelperDirectory,
                isTrustedFile: { _ in false }
            ) == helperDirectory,
            "resolveHelperDirectory falls back to legacy helperDirectory when staged bin/ntfs-preflight is untrusted"
        )
        check(!AppIdentity.isDeveloperIDSigned, "ad-hoc test binary reports AppIdentity.isDeveloperIDSigned == false")
        let serviceInstalledURL = resolvedServiceAppURL(installedPath: "/tmp/installed.app", fileExists: { $0 == "/tmp/installed.app" })
        check(serviceInstalledURL.path == "/tmp/installed.app", "resolvedServiceAppURL prefers installed system service app when present")
        let serviceBundledURL = resolvedServiceAppURL(installedPath: "/nonexistent/helper.app", fileExists: { _ in false })
        check(serviceBundledURL.path.hasSuffix("/NTFSPayload/MountBridge NTFS.app") || serviceBundledURL.path == "/nonexistent/helper.app", "resolvedServiceAppURL falls back cleanly when installed helper is absent")

        // Sealed CodeDirectory / CodeResources verification helpers (zero-TOCTOU script verification)
        let fakeDigest = Data((0..<32).map { UInt8($0) })
        var syntheticCD = Data(count: 136)
        func writeBE32(_ value: UInt32, into data: inout Data, at offset: Int) {
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { bytes in
                data.replaceSubrange(offset..<(offset + 4), with: bytes)
            }
        }
        writeBE32(0xfade0c02, into: &syntheticCD, at: 0)   // magic
        writeBE32(136, into: &syntheticCD, at: 4)          // length
        writeBE32(136, into: &syntheticCD, at: 16)         // hashOffset (3 * 32 = 96 bytes after 40)
        writeBE32(3, into: &syntheticCD, at: 24)           // nSpecialSlots = 3
        syntheticCD[36] = 32                               // hashSize = SHA-256
        syntheticCD[37] = 2                                // hashType = SHA-256
        syntheticCD.replaceSubrange(40..<72, with: fakeDigest) // slot -3 at hashOffset - 3*32 = 40
        check(extractResourceDirectorySHA256(fromCodeDirectory: syntheticCD) == fakeDigest, "extractResourceDirectorySHA256 extracts CSSLOT_RESOURCEDIR SHA-256")
        check(extractResourceDirectorySHA256(fromCodeDirectory: Data([0, 1, 2, 3])) == nil, "extractResourceDirectorySHA256 rejects truncated blobs")

        let syntheticCR: [String: Any] = [
            "files2": [
                "Resources/NTFSPayload/bin/ntfs-3g-nfs": ["hash2": fakeDigest],
            ]
        ]
        let syntheticCRData = try PropertyListSerialization.data(fromPropertyList: syntheticCR, format: .xml, options: 0)
        check(
            sealedFileHash2(inCodeResourcesPlist: syntheticCRData, forRelativePath: "Resources/NTFSPayload/bin/ntfs-3g-nfs") == fakeDigest,
            "sealedFileHash2 extracts sealed SHA-256 hash2 from CodeResources plist"
        )
        check(
            sealedFileHash2(inCodeResourcesPlist: syntheticCRData, forRelativePath: "Resources/NTFSPayload/bin/missing") == nil,
            "sealedFileHash2 returns nil for unsealed resource paths"
        )

        // Buffered receiveLine + Slowloris total monotonic deadline test
        var pair: [Int32] = [-1, -1]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "created AF_UNIX socketpair for receiveLine tests")
        defer { close(pair[0]); close(pair[1]) }

        let msg1 = Data("{\"action\":\"status\"}\n{\"action\":\"next\"}\n".utf8)
        check(sendData(msg1, pair[1]), "sent two JSON lines into socket")
        let line1 = receiveLine(pair[0], limit: 4096, totalTimeout: 2.0)
        let line2 = receiveLine(pair[0], limit: 4096, totalTimeout: 2.0)
        check(line1 == Data("{\"action\":\"status\"}".utf8) && line2 == Data("{\"action\":\"next\"}".utf8), "buffered receiveLine reads exact newline-delimited frames without over-consuming")

        // Limit enforcement
        let tooLong = Data((String(repeating: "x", count: 300) + "\n").utf8)
        check(sendData(tooLong, pair[1]), "sent over-limit line")
        check(receiveLine(pair[0], limit: 128, totalTimeout: 1.0) == nil, "receiveLine rejects payload exceeding limit")

        // Slowloris resistance: trickle 1 byte every 80ms with totalTimeout 0.35s must terminate promptly (~0.35s)
        var slowPair: [Int32] = [-1, -1]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &slowPair) == 0, "created Slowloris test socketpair")
        defer { close(slowPair[0]); close(slowPair[1]) }
        let slowDone = DispatchSemaphore(value: 0)
        let stopTrickle = EjectCancellation()
        let slowWriteFD = slowPair[1]
        DispatchQueue.global().async {
            for _ in 0..<20 {
                if stopTrickle.cancelled { break }
                var byte: UInt8 = 65
                _ = Darwin.write(slowWriteFD, &byte, 1)
                stopTrickle.wait(0.08)
            }
            slowDone.signal()
        }
        let slowStart = ProcessInfo.processInfo.systemUptime
        let slowResult = receiveLine(slowPair[0], limit: 4096, totalTimeout: 0.35)
        let slowElapsed = ProcessInfo.processInfo.systemUptime - slowStart
        stopTrickle.cancel()
        _ = slowDone.wait(timeout: .now() + 1)
        check(slowResult == nil && slowElapsed < 0.9, "receiveLine enforces total monotonic deadline against Slowloris trickle (\(String(format: "%.2fs", slowElapsed)))")

        // HIGH-1: Cryptographic IPC peer authentication (SecRequirement helper, path allowlist, verifyHelperPeer)
        check(derivedAppBundleIdentifier(from: "io.github.mountbridge.ntfs.helper") == "io.github.mountbridge.app", "derivedAppBundleIdentifier maps .ntfs.helper to .app")
        check(derivedAppBundleIdentifier(from: "com.acme.mountbridge.ntfs.helper") == "com.acme.mountbridge.app", "derivedAppBundleIdentifier preserves custom prefix")
        check(derivedAppBundleIdentifier(from: "com.acme.mountbridge.helper") == "com.acme.mountbridge.app", "derivedAppBundleIdentifier maps .helper suffix to .app")

        let reqStr = helperPeerRequirementString(teamID: "ABC1234567", helperBundleID: "com.acme.mountbridge.ntfs.helper")
        check(
            reqStr != nil
                && reqStr!.contains("field.1.2.840.113635.100.6.2.6")
                && reqStr!.contains("field.1.2.840.113635.100.6.1.13")
                && reqStr!.contains("identifier \"io.github.mountbridge.app\"")
                && reqStr!.contains("identifier \"local.mountbridge.app\"")
                && reqStr!.contains("identifier \"com.acme.mountbridge.app\"")
                && reqStr!.contains("certificate leaf[subject.OU] = \"ABC1234567\""),
            "helperPeerRequirementString pins both Developer ID Application OIDs, bundle IDs, and subject.OU"
        )
        var parsedReq: SecRequirement?
        check(
            reqStr != nil && SecRequirementCreateWithString(reqStr! as CFString, SecCSFlags(), &parsedReq) == errSecSuccess && parsedReq != nil,
            "SecRequirementCreateWithString parses helperPeerRequirementString cleanly"
        )
        check(helperPeerRequirementString(teamID: "BAD\"INJECT", helperBundleID: "io.github.mountbridge.ntfs.helper") == nil, "helperPeerRequirementString rejects invalid Team ID characters")

        let toolReqStr = developerIDToolRequirementString(teamID: "ABC1234567")
        var parsedToolReq: SecRequirement?
        check(
            toolReqStr != nil
                && toolReqStr!.contains("field.1.2.840.113635.100.6.2.6")
                && toolReqStr!.contains("field.1.2.840.113635.100.6.1.13")
                && toolReqStr!.contains("subject.OU")
                && SecRequirementCreateWithString(toolReqStr! as CFString, SecCSFlags(), &parsedToolReq) == errSecSuccess
                && parsedToolReq != nil,
            "developerIDToolRequirementString pins Developer ID Application OIDs and parses cleanly"
        )
        check(developerIDToolRequirementString(teamID: "BAD;TEAM") == nil, "developerIDToolRequirementString rejects invalid Team ID characters")

        check(!hasWeakeningEntitlements(nil), "nil entitlements has no weakening flags")
        check(!hasWeakeningEntitlements(["com.apple.security.get-task-allow": false]), "false get-task-allow is not treated as weakening")
        check(hasWeakeningEntitlements(["com.apple.security.get-task-allow": true]), "get-task-allow entitlement rejected")
        check(hasWeakeningEntitlements(["com.apple.security.cs.disable-library-validation": true]), "disable-library-validation entitlement rejected")
        check(hasWeakeningEntitlements(["com.apple.security.cs.allow-dyld-environment-variables": true]), "allow-dyld-environment-variables entitlement rejected")

        // UX-P1 #3: Request.language round-trip and thread-safe IPC localization without mutating UserDefaults
        let langReq = Request(action: "status", device: "", identity: "", language: "ru")
        let encodedLangReq = try JSONEncoder().encode(langReq)
        let decodedLangReq = try JSONDecoder().decode(Request.self, from: encodedLangReq)
        check(decodedLangReq.language == "ru", "Request.language round-trips cleanly through Codable")

        let legacyReqData = Data(#"{"action":"status","device":"","identity":""}"#.utf8)
        let decodedLegacyReq = try JSONDecoder().decode(Request.self, from: legacyReqData)
        check(decodedLegacyReq.language == nil, "Request decodes legacy JSON payloads without language field")

        let defaultsBefore = UserDefaults.standard.string(forKey: L10n.userDefaultsKey)
        let ruStatusReply = handle(Request(action: "status", device: "", identity: "", language: "ru"), 501)
        let defaultsAfter = UserDefaults.standard.string(forKey: L10n.userDefaultsKey)
        let containsCyrillic = ruStatusReply.message.unicodeScalars.contains { scalar in
            (0x0400...0x04FF).contains(scalar.value)
        }
        check(
            containsCyrillic && L10n.overrideLanguage == .en && defaultsBefore == defaultsAfter,
            "handle(status, language: ru) returns localized Russian text without mutating UserDefaults"
        )
        let ruInvalidReply = handle(Request(action: "destroyEverything", device: "disk12s1", identity: valid.identity, language: "ru"), 501)
        check(
            ruInvalidReply.message.contains("Недопустимая команда") && L10n.overrideLanguage == .en,
            "handle(invalid, language: ru) localizes error replies in Russian without mutating global language"
        )

        // Clean GPL OSS status vs private FUSE-T build status (never suggest brew install fuse-t in clean OSS builds)
        let ossRoStatus = ntfsStatusReply(
            backend: NTFSBackendKind.none,
            usesLocalBridge: false,
            backendUnavailable: nil,
            hasPrivateFusetDriver: false,
            hasFuseTServer: false,
            isDeveloperIDSigned: false
        )
        check(
            !ossRoStatus.ok
                && ossRoStatus.code == ReplyCode.unsupported
                && !ossRoStatus.message.contains("brew install --cask fuse-t")
                && ossRoStatus.message.contains("read-only"),
            "clean GPL OSS status returns oss_ro_only with unsupported code and never recommends brew install fuse-t"
        )
        let ossFskitStatus = ntfsStatusReply(
            backend: NTFSBackendKind.fskit,
            usesLocalBridge: false,
            backendUnavailable: nil,
            hasPrivateFusetDriver: false,
            hasFuseTServer: false,
            isDeveloperIDSigned: true
        )
        check(
            !ossFskitStatus.ok
                && ossFskitStatus.code == ReplyCode.unsupported
                && ossFskitStatus.message.contains("FSKit")
                && !ossFskitStatus.message.contains("brew install --cask fuse-t"),
            "clean GPL OSS Developer ID FSKit build returns fskit_ready without recommending brew install fuse-t"
        )
        let privateFusetMissingStatus = ntfsStatusReply(
            backend: NTFSBackendKind.none,
            usesLocalBridge: false,
            backendUnavailable: nil,
            hasPrivateFusetDriver: true,
            hasFuseTServer: false,
            isDeveloperIDSigned: false
        )
        check(
            !privateFusetMissingStatus.ok
                && privateFusetMissingStatus.code == ReplyCode.fusetMissing
                && privateFusetMissingStatus.message.contains("FUSE-T"),
            "private FUSE-T build with ntfs-3g-nfs.bin missing go-nfsv4 reports fusetMissing"
        )

        check(isAllowedAdHocPeerPath("/Applications/MountBridge.app/Contents/MacOS/MountBridge", allowTestPath: false), "ad-hoc allowlist accepts /Applications/MountBridge.app/Contents/MacOS/MountBridge")
        check(!isAllowedAdHocPeerPath("/tmp/Evil.app/Contents/MacOS/MountBridge", allowTestPath: false), "ad-hoc allowlist blocks /tmp/Evil.app/Contents/MacOS/MountBridge")
        check(!isAllowedAdHocPeerPath("/tmp/Evil.app/Contents/MacOS/MountBridge", allowTestPath: true), "ad-hoc allowlist blocks /tmp/Evil.app even with allowTestPath=true")
        check(!isAllowedAdHocPeerPath("/Users/attacker/Fake.app/Contents/MacOS/MountBridge", allowTestPath: false), "ad-hoc allowlist blocks arbitrary Fake.app bundle")
        check(!isAllowedAdHocPeerPath("/bin/sh", allowTestPath: true), "ad-hoc allowlist rejects /bin/sh")
        check(!isAllowedAdHocPeerPath("/usr/bin/python3", allowTestPath: true), "ad-hoc allowlist rejects /usr/bin/python3")
        check(!isAllowedAdHocPeerPath("/tmp/evil", allowTestPath: true), "ad-hoc allowlist rejects arbitrary /tmp binary")
        check(!isAllowedAdHocPeerPath("/tmp/NTFSTests", allowTestPath: true), "ad-hoc allowlist rejects test binary outside .build/")
        check(!isAllowedAdHocPeerPath("/Applications/MountBridge.app/Contents/MacOS/../../MacOS/MountBridge", allowTestPath: false), "ad-hoc allowlist rejects path traversal")
        check(isAllowedAdHocPeerPath("/Users/dev/MountBridge/.build/NTFSTests", allowTestPath: true), "ad-hoc allowlist allows .build/ test binary when allowTestPath=true")
        check(!isAllowedAdHocPeerPath("/Users/dev/MountBridge/.build/NTFSTests", allowTestPath: false), "ad-hoc allowlist rejects .build/ test binary when allowTestPath=false")

        var authPair: [Int32] = [-1, -1]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &authPair) == 0, "created socketpair for verifyHelperPeer")
        defer { close(authPair[0]); close(authPair[1]) }
        let verifiedPeer = verifyHelperPeer(fd: authPair[0], allowAdHocTestPath: true)
        check(verifiedPeer == VerifiedPeer(uid: geteuid(), isDeveloperIDSigned: false), "verifyHelperPeer authenticates peer via LOCAL_PEERTOKEN + SecCodeCopyStaticCode + SecCodeCopyPath")
        check(verifyHelperPeer(fd: authPair[0], allowAdHocTestPath: false) == nil, "verifyHelperPeer rejects .build/ test binary when allowAdHocTestPath=false")

        // Concurrent per-device locking: Disk A and Disk B run concurrently; same-disk serializes
        let pool = DeviceLockPool()
        let diskAEntered = DispatchSemaphore(value: 0)
        let diskBCompleted = DispatchSemaphore(value: 0)
        let releaseDiskA = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            pool.withLock(for: "disk12") {
                diskAEntered.signal()
                _ = releaseDiskA.wait(timeout: .now() + 2)
            }
        }
        check(diskAEntered.wait(timeout: .now() + 2) == .success, "Disk A acquired per-device lock")
        DispatchQueue.global().async {
            pool.withLock(for: "disk14") {
                _ = diskBCompleted.signal()
            }
        }
        check(diskBCompleted.wait(timeout: .now() + 1) == .success, "Disk B runs concurrently without waiting for Disk A")
        releaseDiskA.signal()

        // Same-disk serialization
        final class LockedOrder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [Int] = []
            func append(_ value: Int) { lock.lock(); items.append(value); lock.unlock() }
            var snapshot: [Int] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let order = LockedOrder()
        let firstEntered = DispatchSemaphore(value: 0)
        let bothDone = DispatchGroup()
        bothDone.enter()
        DispatchQueue.global().async {
            pool.withLock(for: "disk12") {
                firstEntered.signal()
                Thread.sleep(forTimeInterval: 0.12)
                order.append(1)
            }
            bothDone.leave()
        }
        _ = firstEntered.wait(timeout: .now() + 1)
        bothDone.enter()
        DispatchQueue.global().async {
            pool.withLock(for: "disk12") {
                order.append(2)
            }
            bothDone.leave()
        }
        _ = bothDone.wait(timeout: .now() + 2)
        check(order.snapshot == [1, 2], "operations on the same physical disk serialize strictly")

        // mountNTFS scenarios
        final class Scenario {
            var volume: Volume?
            var calls: [[String]] = []
            var starts: [Bool] = []
            var preflight = CommandResult(code: 0, text: "")
            var native = CommandResult(code: 0, text: "")
            var driver = Reply(ok: false, message: "driver failed")
            var active = false
            var verified = true
            var blocked = false

            init(_ v: Volume) { volume = v }

            func ops() -> NTFSOperations {
                NTFSOperations(
                    command: { path, args, _ in
                        self.calls.append(args)
                        if path.contains("preflight") { return self.preflight }
                        if args.first == "unmount" {
                            self.volume?.mount = ""
                            return CommandResult(code: 0, text: "")
                        }
                        if self.native.code == 0 && self.verified {
                            self.volume?.mount = "/Volumes/Test"
                            self.volume?.accessKnown = true
                            self.volume?.readOnly = true
                        }
                        return self.native
                    },
                    start: { _, _, _, ro in
                        self.starts.append(ro)
                        if ro && self.verified {
                            self.volume?.mount = "/Volumes/Test"
                            self.volume?.accessKnown = true
                            self.volume?.readOnly = true
                            return Reply(ok: true, message: "ro", code: ReplyCode.ok)
                        }
                        return self.driver
                    },
                    active: { _ in self.active },
                    prepare: { _ in true },
                    wait: {},
                    backendUnavailable: { self.blocked ? "backend unavailable" : nil },
                    prepareLocal: { _ in true },
                    register: { _, _ in true },
                    resolveDestination: { v in ntfsMountToken(v).map { "/Volumes/MountBridge-" + $0 } }
                )
            }

            func perform() -> Reply {
                mountNTFS(volume ?? Volume([:], whole: ""), uid: 501, validate: { _ in self.volume }, operations: ops())
            }
        }

        do {
            var native = valid
            native.mount = "/Volumes/Test"
            native.readOnly = true
            native.accessKnown = true
            func changedWhileChecking(_ change: (inout Volume) -> Void, code: Int32 = 0) -> Bool {
                let scenario = Scenario(native)
                scenario.preflight = CommandResult(code: code, text: "preflight")
                var changed = native
                change(&changed)
                let result = mountNTFS(native, uid: 501,
                    validate: { _ in scenario.calls.isEmpty ? native : changed }, operations: scenario.ops())
                return !result.ok && scenario.starts.isEmpty && scenario.calls == [["/dev/" + native.id]]
            }
            check(changedWhileChecking { $0.readOnly = false }, "preflight never releases a newly writable volume")
            check(changedWhileChecking { $0.accessKnown = false }, "preflight never releases an unverified mount")
            check(changedWhileChecking { $0.mount = "/Volumes/Other" }, "preflight never releases a replacement mount")
            check(changedWhileChecking { $0.diskPilotExport = true }, "preflight respects newly acquired DiskPilot ownership")
            check(changedWhileChecking { $0.locked = true }, "preflight rechecks device eligibility")
            check(changedWhileChecking({ $0.mount = ""; $0.mediaSession = "200" }, code: 21),
                  "native fallback never mounts a replacement after a refused preflight")
            check(changedWhileChecking({ $0.mount = ""; $0.diskPilotExport = true }, code: 21),
                  "native fallback cannot race a newly acquired DiskPilot export")
            let nativeCase = Scenario(native)
            nativeCase.driver = Reply(ok: true, message: "mounted")
            check(nativeCase.perform().ok && nativeCase.calls.last == ["unmount", native.id],
                  "confirmed native read-only volume still hands off to the writer")
            let contender = Scenario(valid)
            var reserved = contender.ops()
            reserved.resolveDestination = { v in contender.calls.isEmpty ? "/Volumes/MountBridge-" + v.uuid : nil }
            check(!mountNTFS(valid, uid: 501, validate: { $0 }, operations: reserved).ok &&
                  contender.starts.isEmpty && contender.calls.count == 1, "a clone occupying the path during preflight stops launch")
            let swapped = Scenario(valid)
            var stale = swapped.ops()
            stale.prepareLocal = { _ in swapped.volume?.mediaSession = "101"; return true }
            check(!mountNTFS(valid, uid: 501, validate: { _ in swapped.volume }, operations: stale).ok &&
                  swapped.starts.isEmpty, "driver launch revalidates after mountpoint preparation")
        }

        // Security C-1 / H-1: mountNTFS refuses untrusted ntfs-preflight before spawning it
        let untrustedPreflightCase = Scenario(valid)
        var untrustedOps = untrustedPreflightCase.ops()
        untrustedOps.trustedExecutable = { _ in false }
        let untrustedReply = mountNTFS(
            valid,
            uid: 501,
            validate: { _ in untrustedPreflightCase.volume },
            operations: untrustedOps
        )
        check(
            !untrustedReply.ok
                && untrustedReply.code == ReplyCode.unsupported
                && untrustedPreflightCase.starts.isEmpty
                && !untrustedPreflightCase.calls.contains(where: { $0 == ["/dev/" + valid.id] }),
            "mountNTFS refuses untrusted ntfs-preflight without spawning it or starting FUSE"
        )

        // Preflight exit code 27 returns journalProgress WITHOUT mounting/unmounting read-only!
        let journalProgressCase = Scenario(valid)
        journalProgressCase.preflight = CommandResult(code: 27, text: "NTFS journal cleanup in progress: 40% complete.")
        let progressReply = journalProgressCase.perform()
        check(
            !progressReply.ok
                && progressReply.code == ReplyCode.journalProgress
                && progressReply.message.contains("40%")
                && !progressReply.message.contains("NTFS journal cleanup in progress: 40% complete.")
                && journalProgressCase.calls.count == 1
                && journalProgressCase.starts.isEmpty,
            "preflight exit code 27 returns localized journalProgress with parsed percent without raw stderr or read-only mount churn"
        )

        // Preflight exit codes 20, 21, 22, 23, 24, 28 map cleanly to localized keys in EN and RU without raw stderr leaks
        for (exitCode, expectedEnFragment) in [
            (Int32(20), "in use"),
            (Int32(21), "chkdsk"),
            (Int32(22), "hibernation"),
            (Int32(23), "journal"),
            (Int32(24), "Fast Startup"),
            (Int32(28), "recovery"),
        ] {
            let pfCase = Scenario(valid)
            pfCase.preflight = CommandResult(code: exitCode, text: "RAW_DIAG_STDERR_\(exitCode) Кириллица")
            let enReply = pfCase.perform()
            check(
                !enReply.ok
                    && enReply.message.localizedCaseInsensitiveContains(expectedEnFragment)
                    && !enReply.message.contains("RAW_DIAG_STDERR_")
                    && !enReply.message.contains("Кириллица"),
                "preflight exit \(exitCode) returns localized EN message without raw stderr leak"
            )
            L10n.withLanguage(.ru) {
                let ruCase = Scenario(valid)
                ruCase.preflight = CommandResult(code: exitCode, text: "RAW_DIAG_STDERR_\(exitCode)")
                let ruReply = ruCase.perform()
                check(
                    !ruReply.ok && !ruReply.message.contains("RAW_DIAG_STDERR_"),
                    "preflight exit \(exitCode) returns localized RU message without raw stderr leak"
                )
            }
        }

        // prune-undo output parsing and localization
        let parsedPrune = parsePruneUndoOutput("Pruned 3 old undo journal(s), kept 2.\n")
        check(parsedPrune?.removed == 3 && parsedPrune?.kept == 2, "parsePruneUndoOutput extracts removed and kept counts")
        let enPruneMsg = localizedPruneUndoSuccessMessage(from: "Pruned 3 old undo journal(s), kept 2.\n")
        check(
            enPruneMsg.contains("3") && enPruneMsg.contains("2") && !enPruneMsg.contains("Pruned "),
            "localizedPruneUndoSuccessMessage localizes counts in EN without raw CLI output"
        )
        L10n.withLanguage(.ru) {
            let ruPruneMsg = localizedPruneUndoSuccessMessage(from: "Pruned 3 old undo journal(s), kept 2.\n")
            let ruFallbackPrune = localizedPruneUndoSuccessMessage(from: "")
            check(
                ruPruneMsg.contains("3") && ruPruneMsg.contains("2") && !ruPruneMsg.contains("Pruned"),
                "localizedPruneUndoSuccessMessage localizes counts in RU"
            )
            check(!ruFallbackPrune.isEmpty && !ruFallbackPrune.contains("Removed"), "empty prune output falls back to localized ntfs.prune_undo.ok")
        }

        let dirty = Scenario(valid); dirty.preflight = CommandResult(code: 1, text: "dirty volume")
        let dirtyReply = dirty.perform()
        check(dirtyReply.code == ReplyCode.readOnlyFallback && dirtyReply.message.contains("read-only") && dirty.starts.isEmpty && dirty.calls.count == 2, "dirty unmounted NTFS gets verified native read-only fallback")

        let failed = Scenario(valid)
        let failedReply = failed.perform()
        check(failedReply.code == ReplyCode.readOnlyFallback && failedReply.message.contains("read-only") && failed.starts == [false], "writer failure restores native read-only access")

        let fuseFallback = Scenario(valid); fuseFallback.native = CommandResult(code: 1, text: "native unsupported")
        let fuseFallbackReply = fuseFallback.perform()
        check(fuseFallbackReply.code == ReplyCode.readOnlyFallback && fuseFallbackReply.message.contains("via the helper driver") && fuseFallback.starts == [false, true], "native read failure tries FUSE with explicit read-only options")

        let uncertain = Scenario(valid); uncertain.driver = Reply(ok: false, message: "unknown", uncertain: true)
        check(uncertain.perform().uncertain == true && uncertain.calls.count == 1 && uncertain.starts == [false], "ambiguous writer result never starts fallback")
        let active = Scenario(valid); active.active = true
        check(active.perform().uncertain == true && active.calls.isEmpty && active.starts.isEmpty, "active driver prevents overlapping mount commands")
        let preflightTimeout = Scenario(valid); preflightTimeout.preflight = CommandResult(code: -2, text: "", timedOut: true)
        check(preflightTimeout.perform().uncertain == true && preflightTimeout.calls.count == 1, "preflight timeout stops fallback")
        let roTimeout = Scenario(valid); roTimeout.native = CommandResult(code: -2, text: "", timedOut: true)
        check(roTimeout.perform().uncertain == true && roTimeout.starts == [false], "native read-only timeout never overlaps FUSE")
        let unverified = Scenario(valid); unverified.verified = false
        check(unverified.perform().uncertain == true && unverified.starts == [false], "native read-only exit zero requires actual mount verification")
        let already = Scenario(valid); already.volume?.mount = "/Volumes/Test"; already.volume?.accessKnown = true; already.volume?.readOnly = false
        check(already.perform().ok && already.calls.isEmpty && already.starts.isEmpty, "existing writable mount is preserved")

        check(explainNTFSDriver("mount(8) returned 69").contains("restart your Mac"), "FSKit launch error gets actionable recovery guidance (EN)")
        L10n.withLanguage(.ru) {
            check(explainNTFSDriver("mount(8) returned 69").contains("перезагрузите"), "FSKit launch error gets actionable recovery guidance (RU)")
        }
        check(options.split(separator: ",").contains("quiet"), "production driver explicitly suppresses vendor setup and error dialogs")
        check(ntfsLocalMountOptions(uid: 501, readOnly: true).split(separator: ",").contains("quiet"), "read-only FUSE fallback also runs without dialogs")

        let blockedBackend = Scenario(valid); blockedBackend.blocked = true
        check(blockedBackend.perform().message.contains("read-only") && blockedBackend.starts.isEmpty && blockedBackend.calls == [["mount", "readOnly", valid.id]], "open circuit goes straight to native reading without preflight or unmount")
        let failedBackend = Scenario(valid); failedBackend.blocked = true; failedBackend.native = CommandResult(code: 1, text: "unavailable")
        _ = failedBackend.perform()
        check(failedBackend.starts.isEmpty, "native fallback failure cannot restart broken driver")
        let existingRead = Scenario(valid); existingRead.blocked = true; existingRead.volume?.mount = "/Volumes/Test"; existingRead.volume?.accessKnown = true
        _ = existingRead.perform()
        check(existingRead.calls.isEmpty && existingRead.starts.isEmpty, "open circuit preserves existing readable mount")

        // Backend circuit atomic 0644 persistence & auto-reopen
        var signature = "boot1-driver1"
        let circuitURL = tmpDir.appendingPathComponent("backend-failure.json")
        let circuit = NTFSBackendCircuit(file: circuitURL, environment: { signature })
        check(circuit.unavailable == nil, "fresh environment permits driver attempt")
        circuit.record("MFMount failure")
        var circuitStat = stat()
        check(circuit.unavailable != nil && lstat(circuitURL.path, &circuitStat) == 0 && (circuitStat.st_mode & 0o777) == 0o644, "backend failure opens circuit and persists atomically at 0644")
        let restarted = NTFSBackendCircuit(file: circuitURL, environment: { signature })
        check(restarted.unavailable != nil, "helper restart preserves failed-backend suppression")
        signature = "boot2-driver1"
        check(restarted.unavailable == nil, "reboot automatically allows a fresh backend attempt")
        signature = "boot1-driver2"
        check(restarted.unavailable == nil, "driver update automatically allows a fresh attempt")
        check(ntfsBackendFailure("MFMount: mount(8) returned 69"), "system backend error classified")
        check(!ntfsBackendFailure("dirty NTFS hibernated volume"), "one damaged disk does not disable backend for all disks")
        check(!ntfsBackendFailure("MFMount: mount(8) returned 16: device busy"), "busy target does not disable backend for other disks")

        let localOptions = ntfsLocalMountOptions(uid: 501)
        check(localOptions.contains("backend=nfs,location=127.0.0.1") && !localOptions.contains("backend=fskit"), "local NTFS transport does not depend on FSKit or name resolution")
        check(localOptions.contains("norecover") && !localOptions.contains("force"), "local transport preserves no-repair NTFS policy")
        check(ntfsLocalMountOptions(uid: 501, readOnly: true).hasSuffix(",ro"), "local transport has explicit read-only fallback")

        do {
            func decode(_ values: [UInt32], bytes: Int = 24) -> Bool? {
                decodeNFSNotResponding(values.map { $0.bigEndian }, reportedBytes: bytes)
            }
            check(decode([0, 24, 1, 1, 1, 0]) == false, "NFS status has no outage flags")
            check(decode([0, 24, 1, 1, 1, 4]) == false, "NFS recovery alone does not mean server failure")
            check(decode([0, 24, 1, 1, 1, 1]) == true, "NFS dead flag is recognized")
            check(decode([0, 24, 1, 1, 1, 2], bytes: 0) == true, "Darwin may return a complete NOTRESP header with zero oldlen")
            check(decode([0, 28, 1, 3, 1, 6, 0], bytes: 28) == true, "NFS outage flags can coexist with other attributes")
            let invalid: [[UInt32]] = [
                [], [0, 24, 1, 1, 1], [1, 24, 1, 1, 1, 0], [0, 20, 1, 1, 1, 0],
                [0, 28, 1, 1, 1, 0], [0, 25, 1, 1, 1, 0, 0], [0, 24, 2, 1, 1, 0],
                [0, 24, 1, 2, 1, 0], [0, 24, 1, 1, 0, 0], [0, 24, 1, 1, 1, .max]
            ]
            for header in invalid {
                check(decode(header, bytes: 0) == nil, "malformed NFS status is unknown")
            }
            check(decode([0, 24, 1, 1, 1, 2], bytes: 20) == nil &&
                  decode([0, 24, 1, 1, 1, 2], bytes: 28) == nil, "NFS response length must fit the supplied buffer")
        }

        let path = "/Volumes/MountBridge-session-123-disk12s1"
        let unixSource = "</private/var/run/mbnfs.AbC123456789/nfs>:/MountBridge-session-123-disk12s1"
        check(localNTFSRecord(MountedFilesystem(path: path, source: unixSource, kind: "nfs", writable: true), path: path),
              "Darwin local socket source matches the exact export")
        do {
            let prefix = unixSource + "/"
            func accepts(_ source: String, kind: String = "nfs") -> Bool {
                let record = MountedFilesystem(path: path, source: source, kind: kind, writable: true)
                return localNTFSRecord(record, path: path)
            }
            for label in ["A", "Моя музыка", "雪", String(repeating: "💾", count: 24)] {
                check(accepts(prefix + label), "Finder export accepts labels up to 96 UTF-8 bytes")
            }
            let invalid = ["", ".", "..", " A", "A ", "A/B", "A:", "<A", "A>", "A\\B",
                           "A\0B", "A\nB", "A\u{1f}B", "A\u{7f}B", String(repeating: "é", count: 48) + "x"]
            for label in invalid {
                check(!accepts(prefix + label), "Finder export rejects unsafe or oversized labels")
            }
            let source = prefix + "MUSIC"
            for bad in [source.replacingOccurrences(of: "mbnfs.", with: "test-mbnfs."),
                        source.replacingOccurrences(of: "AbC", with: "Aa"),
                        source.replacingOccurrences(of: "AbC", with: "AbCD"),
                        source.replacingOccurrences(of: "AbC", with: "A_C"),
                        source.replacingOccurrences(of: "AbC", with: "éC"),
                        source.replacingOccurrences(of: "disk12s1", with: "disk13s1"),
                        source.replacingOccurrences(of: "/private/var/run/", with: "/private/tmp/"),
                        source.replacingOccurrences(of: "/nfs>:", with: "/other>:"),
                        "remote:/MountBridge-session-123-disk12s1/MUSIC",
                        "127.0.0.1:/MountBridge-session-123-disk12s1/MUSIC"] {
                check(!accepts(bad), "Finder display name cannot substitute for the root endpoint or exact export")
            }
            check(!accepts(source, kind: "smbfs"), "only NFS can advertise the local Finder export")
        }
        for bad in [unixSource + "x", unixSource.replacingOccurrences(of: "var/run", with: "tmp"),
                    unixSource.replacingOccurrences(of: "AbC", with: "../")] {
            check(!localNTFSRecord(MountedFilesystem(path: path, source: bad, kind: "nfs", writable: true), path: path),
                  "untrusted Unix socket cannot impersonate a managed export")
        }
        check(localNTFSRecord(MountedFilesystem(path: path, source: "127.0.0.1:/MountBridge-session-123-disk12s1", kind: "nfs", writable: true), path: path), "local NFS mount must match exact export and path")
        check(!localNTFSRecord(MountedFilesystem(path: path, source: "192.168.1.2:/MountBridge-session-123-disk12s1", kind: "nfs", writable: true), path: path), "remote NFS server cannot impersonate a MountBridge mount")
        check(!localNTFSRecord(MountedFilesystem(path: path, source: "127.0.0.1:/other", kind: "nfs", writable: true), path: path), "unrelated local export cannot impersonate a MountBridge mount")
        check(localNTFSReceipt("../../tmp") == nil, "receipt reader rejects path traversal before filesystem access")

        // Handoff scenarios
        final class HandoffCase {
            var volume: Volume?
            var first = Reply(ok: false, message: "NTFS write blocked by safety preflight. Cannot read NTFS metadata: Resource busy", code: ReplyCode.busy)
            var second = Reply(ok: true, message: "mounted", code: ReplyCode.ok)
            var unmountResult = CommandResult(code: 0, text: "")
            var requests = 0, unmounts = 0, restores = 0
            var replace = false, retainMount = false

            init(_ v: Volume) {
                var r = v
                r.mount = "/Volumes/Test"
                r.accessKnown = true
                r.readOnly = true
                volume = r
            }

            func perform() -> Reply {
                let original = volume!
                return mountNTFSWithHandoff(original, operations: NTFSHandoffOperations(
                    request: { _ in
                        self.requests += 1
                        return self.requests == 1 ? self.first : self.second
                    },
                    validate: { _ in self.volume },
                    unmount: { _ in
                        self.unmounts += 1
                        if self.unmountResult.code == 0 && !self.unmountResult.timedOut && !self.retainMount {
                            self.volume?.mount = ""
                        }
                        if self.replace { self.volume?.mediaSession = "replaced" }
                        return self.unmountResult
                    },
                    restore: { _ in
                        self.restores += 1
                        return Reply(ok: true, message: "read only")
                    },
                    wait: {},
                    waitReplay: { _ in false }
                ))
            }
        }

        let handoff = HandoffCase(valid)
        check(handoff.perform().ok && handoff.requests == 2 && handoff.unmounts == 1, "FSKit busy read-only mount gets one ordinary unmount then a fresh helper preflight")
        let managed = HandoffCase(valid)
        managed.volume?.mount = "/Volumes/MountBridge-" + valid.uuid
        check(!managed.perform().ok && managed.unmounts == 0, "handoff never unmounts a managed NFS path via Disk Arbitration")
        let disabledService = HandoffCase(valid)
        disabledService.first = Reply(ok: false, message: "offline", notStarted: true)
        check(!disabledService.perform().ok && disabledService.restores == 0, "offline helper leaves a readable native mount untouched")
        let handoffBusy = HandoffCase(valid); handoffBusy.unmountResult = CommandResult(code: 1, text: "Resource busy")
        check(handoffBusy.perform().retryable == true && handoffBusy.requests == 1, "open files stop handoff and preserve ordinary busy retry")
        let handoffTimeout = HandoffCase(valid); handoffTimeout.unmountResult = CommandResult(code: -2, text: "", timedOut: true)
        check(handoffTimeout.perform().uncertain == true && handoffTimeout.requests == 1, "unmount timeout never starts a second driver request")
        let replacedHandoff = HandoffCase(valid); replacedHandoff.replace = true
        check(!replacedHandoff.perform().ok && replacedHandoff.requests == 1, "replacement after unmount stops handoff")
        let pendingHandoff = HandoffCase(valid); pendingHandoff.retainMount = true
        check(pendingHandoff.perform().uncertain == true && pendingHandoff.requests == 1, "unconfirmed unmount stops handoff")
        let dirtyHandoff = HandoffCase(valid); dirtyHandoff.first = Reply(ok: false, message: "NTFS write blocked. NTFS dirty flag is set")
        check(!dirtyHandoff.perform().ok && dirtyHandoff.unmounts == 0, "dirty NTFS is not treated as a busy FSKit mount")
        let deniedHandoff = HandoffCase(valid); deniedHandoff.first.permissionRequired = true
        check(!deniedHandoff.perform().ok && deniedHandoff.unmounts == 0, "permission denial never unmounts the readable volume")
        let unknownHandoff = HandoffCase(valid); unknownHandoff.first.uncertain = true
        check(unknownHandoff.perform().uncertain == true && unknownHandoff.unmounts == 0, "unknown helper state never overlaps unmount")
        let writableHandoff = HandoffCase(valid); writableHandoff.volume?.readOnly = false
        check(!writableHandoff.perform().ok && writableHandoff.unmounts == 0, "writable mount is never handed off")
        let internalHandoff = HandoffCase(valid); internalHandoff.volume?.internalDisk = true
        check(!internalHandoff.perform().ok && internalHandoff.unmounts == 0, "internal disk is never handed off")
        let vanishedService = HandoffCase(valid); vanishedService.second = Reply(ok: false, message: "service unavailable", notStarted: true)
        check(!vanishedService.perform().ok && vanishedService.restores == 1, "known unsent request restores native reading after handoff")
        let lostReply = HandoffCase(valid); lostReply.second = Reply(ok: false, message: "unknown", uncertain: true)
        check(lostReply.perform().uncertain == true && lostReply.restores == 0, "lost helper reply never starts a competing fallback")

        // Unmounted volume still calls waitReplay when first request returns uncertain
        var unmountedReplayCalls = 0
        var unmountedRequests = 0
        let unmountedReply = mountNTFSWithHandoff(valid, operations: NTFSHandoffOperations(
            request: { _ in
                unmountedRequests += 1
                if unmountedRequests == 1 {
                    return Reply(ok: false, message: "timeout", uncertain: true, code: ReplyCode.uncertain)
                }
                return Reply(ok: true, message: "mounted", code: ReplyCode.ok)
            },
            validate: { _ in valid },
            unmount: { _ in CommandResult(code: 0, text: "") },
            restore: { _ in Reply(ok: true, message: "ro") },
            wait: {},
            journalNote: { _, _ in nil },
            waitReplay: { _ in unmountedReplayCalls += 1; return true }
        ))
        check(unmountedReply.ok && unmountedReplayCalls == 1 && unmountedRequests == 2, "mountNTFSWithHandoff calls waitReplay even when volume was not initially mounted RO")

        // Structured ReplyCode.journalProgress rounds WITHOUT RO mount/unmount churn
        final class StructuredJournalCase {
            var volume: Volume?
            var progressRounds: Int
            var finalReply = Reply(ok: true, message: "NTFS mounted for reading and writing", code: ReplyCode.ok)
            var requests = 0, unmounts = 0, notes = 0

            init(_ v: Volume, progressRounds: Int) {
                var r = v; r.mount = "/Volumes/Test"; r.accessKnown = true; r.readOnly = true
                volume = r
                self.progressRounds = progressRounds
            }

            func perform() -> Reply {
                mountNTFSWithHandoff(volume!, operations: NTFSHandoffOperations(
                    request: { _ in
                        self.requests += 1
                        if self.volume?.mount.isEmpty == false {
                            return Reply(ok: false, message: "NTFS write blocked. Cannot read NTFS metadata: Resource busy", code: ReplyCode.busy)
                        }
                        if self.progressRounds > 0 {
                            self.progressRounds -= 1
                            // Protocol v6: stays unmounted between rounds, returns structured code!
                            return Reply(ok: false, message: "NTFS journal cleanup is in progress (40%).", code: ReplyCode.journalProgress)
                        }
                        return self.finalReply
                    },
                    validate: { _ in self.volume },
                    unmount: { _ in self.unmounts += 1; self.volume?.mount = ""; return CommandResult(code: 0, text: "") },
                    restore: { _ in Reply(ok: true, message: "read only") },
                    wait: {},
                    journalNote: { _, _ in self.notes += 1; return "journal note" },
                    waitReplay: { _ in false }
                ))
            }
        }

        let slowJournal = StructuredJournalCase(valid, progressRounds: 3)
        let slowReply = slowJournal.perform()
        check(slowReply.ok && slowReply.code == ReplyCode.journalRecovered && slowJournal.unmounts == 1 && slowReply.message.hasSuffix("\njournal note"), "structured journalProgress resumes cleanly with only 1 initial RO unmount and sets journalRecovered code")

        let endlessJournal = StructuredJournalCase(valid, progressRounds: 100)
        var streamedProgress: [String] = []
        let endlessReply = mountNTFSWithHandoff(endlessJournal.volume!, operations: NTFSHandoffOperations(
            request: { _ in
                endlessJournal.requests += 1
                if endlessJournal.volume?.mount.isEmpty == false {
                    return Reply(ok: false, message: "NTFS write blocked. Cannot read NTFS metadata: Resource busy", code: ReplyCode.busy)
                }
                return Reply(ok: false, message: "Clearing the NTFS journal… 40%", code: ReplyCode.journalProgress)
            },
            validate: { _ in endlessJournal.volume },
            unmount: { _ in endlessJournal.unmounts += 1; endlessJournal.volume?.mount = ""; return CommandResult(code: 0, text: "") },
            restore: { _ in Reply(ok: true, message: "read only") },
            wait: {},
            journalNote: { _, _ in endlessJournal.notes += 1; return "journal note" },
            waitReplay: { _ in false }
        ), progress: { text in
            streamedProgress.append(text)
        })
        check(
            !endlessReply.ok
                && endlessReply.code == ReplyCode.journalProgress
                && endlessReply.retryable == true
                && endlessJournal.requests == ntfsJournalRounds + 1
                && endlessJournal.notes == 0
                && streamedProgress.count == ntfsJournalRounds - 1
                && endlessReply.message.contains("40%")
                && endlessReply.message.contains("Enable Write")
                && !endlessReply.message.contains("Continuing automatically"),
            "journal recovery streams live progress and returns honest paused message instead of stuck continuing banner"
        )

        let lostJournal = StructuredJournalCase(valid, progressRounds: 1)
        lostJournal.finalReply = Reply(ok: false, message: "progress", uncertain: true, code: ReplyCode.journalProgress)
        check(lostJournal.perform().uncertain == true, "uncertain helper state stops journal rounds")

        check(ntfsJournalNote("disk12s1", directory: FileManager.default.temporaryDirectory.path) == nil, "journal note is accepted only from the root-owned service directory")
        check(ntfsJournalNote("../../tmp") == nil, "journal note reader rejects path traversal")

        func vol(_ id: String, mount: String, readOnly: Bool, known: Bool = true) -> Volume {
            var v = Volume(["DeviceIdentifier": id, "FilesystemType": "ntfs", "Internal": false, "VolumeUUID": "ABCD", "DeviceTreePath": "usb1"], whole: "disk12")
            v.mount = mount; v.readOnly = readOnly; v.accessKnown = known; return v
        }
        let ro = vol("disk12s1", mount: "/Volumes/E", readOnly: true)
        let rw = vol("disk12s1", mount: "/Volumes/MountBridge-U", readOnly: false)
        check(writableAgain([ro.identity: "blocked"], volumes: [ro]).isEmpty, "a write failure note stays while the volume is still read-only")
        check(writableAgain([rw.identity: "blocked"], volumes: [rw]) == [rw.identity], "a write failure note is cleared once the same volume is writable")
        check(writableAgain([rw.identity: "blocked"], volumes: [vol("disk12s1", mount: "/Volumes/E", readOnly: false, known: false)]).isEmpty, "unconfirmed access does not clear the note")
        check(writableAgain(["other": "blocked"], volumes: [rw]).isEmpty, "notes of other volumes are untouched")

        let legacy = try JSONDecoder().decode(NTFSJournalNote.self, from: Data(#"{"device":"disk12s1","time":1,"bytes":4096}"#.utf8))
        check(ntfsJournalNoteMessage(legacy).contains("cleared it automatically"), "legacy clear note localized in English")
        let replay = try JSONDecoder().decode(NTFSJournalNote.self, from: Data(#"{"device":"disk12s1","time":1,"bytes":0,"kind":"replay","writes":37}"#.utf8))
        check(ntfsJournalNoteMessage(replay).contains("replayed") && ntfsJournalNoteMessage(replay).contains("37"), "replay note localized in English with block count")
        L10n.withLanguage(.ru) {
            check(ntfsJournalNoteMessage(legacy).contains("очистил"), "legacy clear note localized in Russian")
            check(ntfsJournalNoteMessage(replay).contains("применил") && ntfsJournalNoteMessage(replay).contains("37"), "replay note localized in Russian with block count")
        }

        // Security & hardening regressions (SEC HIGH-4, CRIT-2, verifyHelperPeer, M7)
        check(!isTrustedRootOwnedFile(path: "/bin/sh\0"), "isTrustedRootOwnedFile rejects embedded NUL byte")
        check(
            L10n.isTrustedRootOwnedLocalizationFile(at: "/System/Library/CoreServices/SystemVersion.plist"),
            "isTrustedRootOwnedLocalizationFile accepts root-owned non-writable regular file without +x"
        )
        let untrustedStrings = tmpDir.appendingPathComponent("Localizable.strings").path
        try Data("\"k\" = \"v\";\n".utf8).write(to: URL(fileURLWithPath: untrustedStrings))
        check(
            !L10n.isTrustedRootOwnedLocalizationFile(at: untrustedStrings),
            "isTrustedRootOwnedLocalizationFile rejects user-owned localization file"
        )
        check(
            !L10n.isTrustedRootOwnedLocalizationFile(at: "/System/Library/CoreServices/SystemVersion.plist\0"),
            "isTrustedRootOwnedLocalizationFile rejects NUL byte"
        )

        // All-zero CSSLOT_RESOURCEDIR digest rejected
        var zeroCD = syntheticCD
        zeroCD.replaceSubrange(40..<72, with: Data(repeating: 0, count: 32))
        check(extractResourceDirectorySHA256(fromCodeDirectory: zeroCD) == nil, "extractResourceDirectorySHA256 rejects all-zero digest")

        // Expanded weakening entitlement keys
        check(hasWeakeningEntitlements(["com.apple.security.cs.debugger": true]), "cs.debugger entitlement rejected")
        check(hasWeakeningEntitlements(["com.apple.security.cs.disable-executable-page-protection": true]), "disable-executable-page-protection entitlement rejected")

        // Request.unmountTimeout Codable + clampedUnmountTimeout (P1-9)
        let sleepReq = Request(action: "unmount", device: "disk12s1", identity: valid.identity, unmountTimeout: 5)
        let encodedSleepReq = try JSONEncoder().encode(sleepReq)
        let decodedSleepReq = try JSONDecoder().decode(Request.self, from: encodedSleepReq)
        check(decodedSleepReq.unmountTimeout == 5, "Request.unmountTimeout round-trips through Codable")
        check(decodedLegacyReq.unmountTimeout == nil, "legacy JSON Request decodes unmountTimeout as nil")
        check(
            clampedUnmountTimeout(nil) == 60.0
                && clampedUnmountTimeout(0) == 2.0
                && clampedUnmountTimeout(1) == 2.0
                && clampedUnmountTimeout(5) == 5.0
                && clampedUnmountTimeout(120) == 60.0,
            "clampedUnmountTimeout enforces 2...60s sleep bounds"
        )

        // M7: receiveLineDetailed distinguishes immediate peer EOF (rejected connection) from timeout
        var eofPair: [Int32] = [-1, -1]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &eofPair) == 0, "created socketpair for immediate EOF test")
        close(eofPair[1])
        let eofOutcome = receiveLineDetailed(eofPair[0], limit: 4096, totalTimeout: 2.0)
        close(eofPair[0])
        check(eofOutcome == .closedImmediately, "receiveLineDetailed reports closedImmediately on immediate peer EOF")

        var timeoutPair: [Int32] = [-1, -1]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &timeoutPair) == 0, "created socketpair for timeout test")
        let timeoutOutcome = receiveLineDetailed(timeoutPair[0], limit: 4096, totalTimeout: 0.15)
        close(timeoutPair[0])
        close(timeoutPair[1])
        check(timeoutOutcome == .timedOut, "receiveLineDetailed reports timedOut when peer stays silent")

        // C1: Cloned NTFS UUID mountpoint disambiguation + MountTransitionTracker stale f_fsid guard
        let cloneA = Volume(
            [
                "DeviceIdentifier": "disk12s1",
                "FilesystemType": "ntfs",
                "Internal": false,
                "VolumeUUID": "CLONED-UUID-1",
                "DeviceTreePath": "usb1",
                "MediaSession": "1001",
            ],
            whole: "disk12"
        )
        let cloneB = Volume(
            [
                "DeviceIdentifier": "disk14s1",
                "FilesystemType": "ntfs",
                "Internal": false,
                "VolumeUUID": "CLONED-UUID-1",
                "DeviceTreePath": "usb2",
                "MediaSession": "1002",
            ],
            whole: "disk14"
        )
        let cloneAReceipt = NTFSLocalMount(
            device: cloneA.id,
            identity: cloneA.identity,
            path: "/Volumes/MountBridge-CLONED-UUID-1",
            source: "127.0.0.1:/MountBridge-CLONED-UUID-1"
        )
        let cloneBDest = resolveNTFSMountDestination(
            for: cloneB,
            receipts: [cloneAReceipt],
            mounted: [],
            isAlive: { $0.device == cloneA.id },
            isAttached: { _ in true }
        )
        check(
            cloneBDest == "/Volumes/MountBridge-CLONED-UUID-1-disk14s1"
                && isValidNTFSMountPath(cloneBDest!, for: cloneB)
                && !isValidNTFSMountPath("/Volumes/MountBridge-CLONED-UUID-1-disk12s1", for: cloneB),
            "cloned NTFS UUID disambiguates second drive mountpoint with device suffix"
        )
        let cloneARemountDest = resolveNTFSMountDestination(
            for: cloneA,
            receipts: [cloneAReceipt],
            mounted: [],
            isAlive: { _ in true }
        )
        check(cloneARemountDest == nil, "the same drive cannot start a second writer while its previous guard drains")
        check(resolveNTFSMountDestination(for: cloneA, receipts: [], mounted: [], isAlive: { _ in false }) == cloneAReceipt.path,
              "a cleanly drained drive reuses its primary mountpoint")
        do {
            var acknowledged = 0
            func drain(_ remaining: NTFSLocalMount?, _ exit: Int32?) -> Reply {
                confirmNTFSDrain(cloneAReceipt, remaining: remaining, driverExit: exit) { acknowledged += 1 }
            }
            check(drain(nil, 0).ok, "a clean close and released receipt confirm the drain")
            check(drain(nil, 1).uncertain == true, "nonzero driver exit blocks eject after write-back failure")
            check(drain(cloneAReceipt, nil).uncertain == true && acknowledged == 1,
                  "preserved receipt conveys close failure after helper restart")
            var replacement = cloneAReceipt
            replacement.identity = cloneB.identity
            check(drain(replacement, nil).uncertain == true && acknowledged == 1,
                  "drain never removes a replacement attachment receipt")
        }

        do {
            let endpoint = "</private/var/run/mbnfs.a1b2c3d4e5f6/nfs>:/MountBridge-CLONED-UUID-1"
            func confirmed(_ v: Volume?, running: Bool = true, readOnly: Bool = false, source: String? = nil) -> Bool {
                let path = cloneAReceipt.path
                let record = MountedFilesystem(path: path, source: source ?? endpoint,
                                               kind: "nfs", writable: true)
                return confirmsLocalNTFSStart(cloneA, path: path, record: record, readOnly: readOnly,
                                              backend: NTFSBackendKind.localNFS, live: v, running: running)
            }
            check(confirmed(cloneA), "local startup confirms the Unix endpoint and the same live attachment")
            check(!confirmed(cloneA, running: false), "an exited driver cannot claim a successful mount")
            check(!confirmed(nil) && !confirmed(cloneB), "unplug and clone swaps stop startup confirmation")
            check(!confirmed(cloneA, readOnly: true), "a writable mount cannot confirm a read-only request")
            check(!confirmed(cloneA, source: cloneAReceipt.source), "a legacy loopback export cannot confirm a Unix server launch")
            let finder = endpoint + "/MUSIC"
            check(confirmed(cloneA, source: finder), "Finder export confirms the same live attachment")
            check(!confirmed(cloneB, source: finder) && !confirmed(cloneA, running: false, source: finder),
                  "the label cannot authorize a different attachment or a stopped guard")
            check(!confirmed(cloneA, source: finder + "/extra"), "the endpoint prefix alone cannot confirm a mount")
        }

        let oldMount = MountedFilesystem(path: cloneAReceipt.path, source: cloneAReceipt.source, kind: "nfs", writable: true)
        func destination(_ disk: Volume, _ receipts: [NTFSLocalMount], _ mounts: [MountedFilesystem], clone: Bool = false) -> String? {
            resolveNTFSMountDestination(for: disk, receipts: receipts, mounted: mounts,
                                        isAlive: { _ in true }, isAttached: { _ in clone })
        }
        var replugged = cloneA
        replugged.id = "disk13s2"
        replugged.whole = "disk13"
        replugged.mediaSession = "2002"
        check(destination(replugged, [cloneAReceipt], [oldMount]) == nil, "running server for vanished disk cannot masquerade as a clone")
        check(destination(replugged, [], [oldMount]) == nil, "unclaimed NFS path blocks remount")
        let legacyMount = MountedFilesystem(path: "/Volumes/DiskPilot-CLONED-UUID-1",
                                       source: "127.0.0.1:/DiskPilot-CLONED-UUID-1", kind: "nfs", writable: true)
        check(destination(replugged, [], [legacyMount]) == nil, "legacy bridge still owns the UUID, leave it untouched")
        check(destination(replugged, [], []) == cloneAReceipt.path, "reconnected volume reclaims path after drain")
        var recycled = cloneA
        recycled.mediaSession = "2003"
        check(destination(recycled, [cloneAReceipt], []) == nil, "recycled BSD name cannot overwrite an active guard")
        let occupied = MountedFilesystem(path: cloneBDest!, source: "foreign", kind: "apfs", writable: true)
        check(destination(cloneB, [cloneAReceipt], [oldMount, occupied], clone: true) == nil, "never stack a clone on a foreign mount")
        let reconnect = Scenario(replugged)
        var reconnectOps = reconnect.ops()
        reconnectOps.resolveDestination = { destination($0, [cloneAReceipt], [oldMount]) }
        let denied = mountNTFS(replugged, uid: 501, validate: { $0 }, operations: reconnectOps)
        check(denied.code == ReplyCode.busy && denied.retryable == true && reconnect.calls.isEmpty && reconnect.starts.isEmpty,
              "stale sessions block preflight and driver launch without touching the reattached disk")
        var missingSession = cloneA
        missingSession.mediaSession = "0"
        let missing = Scenario(missingSession)
        check(!missing.perform().ok && missing.calls.isEmpty, "unconfirmed attachment cannot enter preflight")

        let disambiguatedFuse = Volume(
            [
                "DeviceIdentifier": "disk14s1",
                "FilesystemType": "macfuse-local",
                "MountPoint": "/Volumes/MountBridge-CLONED-UUID-1-disk14s1",
                "VolumeUUID": "driver-uuid",
                "Internal": false,
                "DeviceTreePath": "usb2",
                "MediaSession": "1002",
            ],
            whole: "disk14"
        )
        check(disambiguatedFuse.uuid == "CLONED-UUID-1" && disambiguatedFuse.identity == cloneB.identity, "disambiguated macfuse mountpoint preserves cloned volume identity")

        let staleNFS = MountedFilesystem(path: "/Volumes/MountBridge-STALE", source: "127.0.0.1:/MountBridge-STALE", kind: "nfs", writable: true, fsid0: 100, fsid1: 200)
        let freshNFS = MountedFilesystem(path: "/Volumes/MountBridge-STALE", source: "127.0.0.1:/MountBridge-STALE", kind: "nfs", writable: true, fsid0: 101, fsid1: 200)
        var tracker = MountTransitionTracker(priorMount: staleNFS)
        check(!tracker.accept(currentMount: staleNFS), "MountTransitionTracker rejects unchanged stale NFS f_fsid")
        check(tracker.accept(currentMount: freshNFS), "MountTransitionTracker accepts mount once new f_fsid appears")
        var disappearTracker = MountTransitionTracker(priorMount: staleNFS)
        check(!disappearTracker.accept(currentMount: nil), "MountTransitionTracker records disappearance of prior stale mount")
        check(disappearTracker.accept(currentMount: staleNFS), "MountTransitionTracker accepts remount after prior mount disappeared")

        // C2: readOnlyFallback receipt registration without invoking fallback()
        let roFallbackCase = Scenario(valid)
        roFallbackCase.driver = Reply(ok: false, message: "NTFS volume mounted read-only.", code: ReplyCode.readOnlyFallback)
        var roRegisterCalls = 0
        var roFallbackOps = roFallbackCase.ops()
        roFallbackOps.register = { _, _ in roRegisterCalls += 1; return true }
        let roFallbackReply = mountNTFS(valid, uid: 501, validate: { _ in roFallbackCase.volume }, operations: roFallbackOps)
        check(
            !roFallbackReply.ok
                && roFallbackReply.code == ReplyCode.readOnlyFallback
                && roRegisterCalls == 1
                && roFallbackCase.starts == [false]
                && roFallbackCase.calls.count == 1,
            "mountNTFS registers receipt on readOnlyFallback and returns directly without calling fallback()"
        )

        var roUnconfirmedOps = roFallbackCase.ops()
        roUnconfirmedOps.register = { _, _ in false }
        let roUnconfirmedReply = mountNTFS(valid, uid: 501, validate: { _ in roFallbackCase.volume }, operations: roUnconfirmedOps)
        check(roUnconfirmedReply.uncertain == true && roUnconfirmedReply.code == ReplyCode.uncertain, "mountNTFS reports uncertain when readOnlyFallback receipt registration fails")

        var nativeArgs = [String]()
        func simulatedFSKit(kind: String, writable: Bool, readOnly: Bool = false, enabled: Bool = true) -> Reply {
            nativeArgs = []
            let path = cloneAReceipt.path
            return mountFSKitNTFS(cloneA, path: path, readOnly: readOnly,
                status: { Reply(ok: enabled, message: "test", backendKind: NTFSBackendKind.fskit) },
                prepare: { _ in true },
                command: { nativeArgs = $0; return CommandResult(code: 0, text: "") },
                snapshot: { nativeArgs.isEmpty ? [] : [MountedFilesystem(path: path, source: "/dev/" + cloneA.id,
                                                                       kind: kind, writable: writable)] },
                validate: { $0 }, cleanup: { _ in preconditionFailure("unexpected cleanup") })
        }
        check(simulatedFSKit(kind: "mbntfs", writable: true).ok &&
              nativeArgs == ["-F", "-k", "-t", "mbntfs", "-o", "rw,nodev,nosuid", "/dev/" + cloneA.id, cloneAReceipt.path],
              "native FSKit selects the embedded module directly")
        check(simulatedFSKit(kind: "macfuse", writable: true).uncertain == true, "foreign mount cannot confirm FSKit")
        check(simulatedFSKit(kind: "mbntfs", writable: false).code == ReplyCode.readOnlyFallback, "read-only mount never reports write success")
        check(simulatedFSKit(kind: "mbntfs", writable: true, readOnly: true).uncertain == true, "reject unexpected writable mount")
        check(!simulatedFSKit(kind: "mbntfs", writable: true, enabled: false).ok && nativeArgs.isEmpty, "disabled FSKit never issues a mount")

        // H9: NTFSDriverJob pipe drain & UTF-8 tail decoding past 16 KB ring boundary
        let utf8Job = try NTFSDriverJob(
            testingExecutable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                "/usr/bin/python3 -c 'import sys; sys.stdout.write(\"Кириллица\" * 1200 + \"_MARKER_TAIL_UTF8\")'",
            ]
        )
        utf8Job.process.waitUntilExit()
        let jobDiag = utf8Job.diagnostics
        check(!jobDiag.isEmpty && jobDiag.hasSuffix("_MARKER_TAIL_UTF8"), "NTFSDriverJob drains pipe on exit and decodes multi-byte UTF-8 tail cleanly")

        // P0-4(3): FSKit pluginkit detection & ntfsStatusReply readiness
        let pkEnabled = """
             com.apple.fskit.msdos((null))\tUUID1\t2026-08-06\t/System/Library/ExtensionKit/Extensions/com.apple.fskit.msdos.appex
        +    io.github.mountbridge.fskit.ntfs(1.0.0)\tUUID2\t2026-12-09\t/Applications/MountBridge.app/Contents/Extensions/MountBridgeNTFS.appex
        """
        let pkDisabled = "     io.github.mountbridge.fskit.ntfs(1.0.0)\tUUID2\t2026-12-09\t/Applications/MountBridge.app/Contents/Extensions/MountBridgeNTFS.appex\n"
        check(isFSKitExtensionEnabledInPluginkitOutput(pkEnabled), "pluginkit parser detects enabled MountBridge FSKit extension")
        check(!isFSKitExtensionEnabledInPluginkitOutput(pkDisabled), "pluginkit parser treats unelected FSKit extension as not enabled")

        let localWithoutBroadAccess = ntfsStatusReply(
            backend: NTFSBackendKind.localNFS, usesLocalBridge: true, hasFullDiskAccess: false)
        check(localWithoutBroadAccess.ok, "local NFS checks access on the target volume")
        var recoveryPartition = valid
        recoveryPartition.content = "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"
        check(!validNTFSTarget(recoveryPartition), "Windows recovery partition is not a writer target")
        let fskitEnabledReady = ntfsStatusReply(
            backend: NTFSBackendKind.fskit,
            usesLocalBridge: false,
            backendUnavailable: nil,
            hasPrivateFusetDriver: false,
            hasFuseTServer: false,
            isDeveloperIDSigned: true,
            fskitEnabled: true,
            hasFullDiskAccess: true
        )
        check(fskitEnabledReady.ok && fskitEnabledReady.code == ReplyCode.ok, "Developer ID FSKit status reports ok when extension enabled and FDA confirmed")

        let fskitNoFDA = ntfsStatusReply(
            backend: NTFSBackendKind.fskit,
            usesLocalBridge: false,
            backendUnavailable: nil,
            hasPrivateFusetDriver: false,
            hasFuseTServer: false,
            isDeveloperIDSigned: true,
            fskitEnabled: true,
            hasFullDiskAccess: false
        )
        check(!fskitNoFDA.ok && fskitNoFDA.permissionRequired == true && fskitNoFDA.code == ReplyCode.permissionRequired, "Developer ID FSKit status reports permissionRequired when helper lacks FDA")

        // Protocol v10: single-use format authorization ticket validation & anti-replay guarantees
        do {
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent("mb-auth-test-\(UUID().uuidString)")
            let authDir = parent.appendingPathComponent("format-auth")
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try FileManager.default.createDirectory(at: authDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: parent) }

            let me = getuid()
            let nowEpoch: Int64 = 1_800_000_000
            let req = Request(
                action: "format",
                device: "disk12",
                identity: "777",
                formatLabel: "Archive",
                formatScheme: "GPT",
                formatSize: 1_000_000_000,
                formatMediaName: "Studio SSD",
                formatSession: "777"
            )
            func writeTicket(
                token: String,
                uid: UInt32 = UInt32(me),
                whole: String = "disk12",
                label: String = "Archive",
                scheme: String = "GPT",
                size: Int64 = 1_000_000_000,
                mediaName: String = "Studio SSD",
                mediaSession: String = "777",
                issuedAt: Int64 = nowEpoch,
                expiresAt: Int64 = nowEpoch + 60,
                mode: Int = 0o600
            ) throws -> URL {
                let ticket = FormatAuthorizationTicket(
                    token: token,
                    uid: uid,
                    whole: whole,
                    label: label,
                    scheme: scheme,
                    size: size,
                    mediaName: mediaName,
                    mediaSession: mediaSession,
                    issuedAt: issuedAt,
                    expiresAt: expiresAt
                )
                let url = authDir.appendingPathComponent("token-\(token).json")
                let data = try JSONEncoder().encode(ticket)
                try data.write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
                return url
            }

            let tok1 = String(repeating: "a", count: 64)
            _ = try writeTicket(token: tok1)
            check(
                consumeFormatAuthorizationTicket(token: tok1, request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch + 5),
                "valid single-use format authorization ticket succeeds once"
            )
            check(
                !consumeFormatAuthorizationTicket(token: tok1, request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch + 6),
                "replaying an already consumed format authorization ticket is rejected"
            )

            let tokWrongUID = String(repeating: "b", count: 64)
            _ = try writeTicket(token: tokWrongUID, uid: UInt32(me) + 1)
            check(
                !consumeFormatAuthorizationTicket(token: tokWrongUID, request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch + 5),
                "format ticket for a different UID is rejected and unlinked"
            )
            check(!FileManager.default.fileExists(atPath: authDir.appendingPathComponent("token-\(tokWrongUID).json").path), "rejected format ticket is still consumed")

            let tokWrongLabel = String(repeating: "c", count: 64)
            _ = try writeTicket(token: tokWrongLabel, label: "OtherLabel")
            check(
                !consumeFormatAuthorizationTicket(token: tokWrongLabel, request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch + 5),
                "format ticket with mismatched volume label is rejected"
            )

            let tokExpired = String(repeating: "d", count: 64)
            _ = try writeTicket(token: tokExpired, issuedAt: nowEpoch - 120, expiresAt: nowEpoch - 60)
            check(
                !consumeFormatAuthorizationTicket(token: tokExpired, request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch),
                "expired format ticket is rejected"
            )

            let tokHardLink = String(repeating: "e", count: 64)
            let hlURL = try writeTicket(token: tokHardLink)
            let hlAlias = authDir.appendingPathComponent("alias.json")
            try FileManager.default.linkItem(at: hlURL, to: hlAlias)
            check(
                !consumeFormatAuthorizationTicket(token: tokHardLink, request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch + 5),
                "hard-linked format ticket (st_nlink > 1) is rejected"
            )
            try? FileManager.default.removeItem(at: hlAlias)

            check(
                !consumeFormatAuthorizationTicket(token: "NOT-A-VALID-HEX-TOKEN", request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch + 5),
                "malformed format authorization token is rejected"
            )

            let tokBadMode = String(repeating: "f", count: 64)
            _ = try writeTicket(token: tokBadMode)
            try FileManager.default.setAttributes([.posixPermissions: 0o720], ofItemAtPath: authDir.path)
            check(
                !consumeFormatAuthorizationTicket(token: tokBadMode, request: req, peerUID: me, authDirectory: authDir.path, expectedOwner: me, now: nowEpoch + 5),
                "group-writable format authorization directory is rejected"
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: authDir.path)
        }

        print("\(n) NTFS checks passed")
    }
}
