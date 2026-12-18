// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct FormatTests {
    static func main() {
        let savedLanguage = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLanguage }
        L10n.overrideLanguage = .en

        var n = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, "FAIL: " + name)
            print("PASS: " + name)
            n += 1
        }

        // Whole disk validation
        check(validWholeDisk("disk7"), "whole disk identifier accepted")
        for bad in ["disk7s2", "/dev/disk7", "disk7;id", "", "disk-1", "disk7\n"] {
            check(!validWholeDisk(bad), "partition or malformed disk rejected as whole: \(String(reflecting: bad))")
        }

        // Label validation (including unified leading '-' prohibition across ALL formats including NTFS)
        check(validateDiskLabel("MountBridgeData", format: .ntfs).ok, "valid NTFS label accepted")
        check(validateDiskLabel("  Диск 2026  ", format: .ntfs).sanitized == "Диск 2026", "NTFS Unicode label trimmed")
        check(!validateDiskLabel("", format: .ntfs).ok, "empty label rejected")
        check(!validateDiskLabel("-leading", format: .ntfs).ok, "NTFS leading hyphen rejected")
        check(!validateDiskLabel("  -leading", format: .ntfs).ok, "NTFS whitespace+leading hyphen rejected")
        check(!validateDiskLabel("-exfat", format: .exfat).ok, "ExFAT leading hyphen rejected")
        check(!validateDiskLabel("-FAT", format: .fat32).ok, "FAT32 leading hyphen rejected")
        check(!validateDiskLabel("-apfs", format: .apfs).ok, "APFS leading hyphen rejected")
        check(!validateDiskLabel("-hfs", format: .jhfsPlus).ok, "HFS+ leading hyphen rejected")
        check(validateDiskLabel("my-drive-1", format: .ntfs).ok, "NTFS internal hyphen still allowed")
        check(!validateDiskLabel(String(repeating: "a", count: 33), format: .ntfs).ok, "NTFS label > 32 chars rejected")
        check(validateDiskLabel(String(repeating: "a", count: 32), format: .ntfs).ok, "NTFS label == 32 chars accepted")
        for bad in ["a/b", "a\\b", "a:b", "a*b", "a?b", "a\"b", "a<b", "a>b", "a|b", "a\nb"] {
            check(!validateDiskLabel(bad, format: .ntfs).ok, "NTFS forbidden char rejected: \(String(reflecting: bad))")
        }
        check(validateDiskLabel("MACDATA26", format: .exfat).ok, "ExFAT 9-char label accepted")
        check(!validateDiskLabel("TwelveCharss", format: .exfat).ok, "ExFAT > 11 chars rejected")
        let fat = validateDiskLabel("macdata_26", format: .fat32)
        check(fat.ok && fat.sanitized == "MACDATA_26", "FAT32 label uppercased and accepted")
        check(!validateDiskLabel("Кириллица", format: .fat32).ok, "FAT32 non-ASCII label rejected")
        check(!validateDiskLabel("TOO_LONG_LABEL", format: .fat32).ok, "FAT32 > 11 chars rejected")
        check(validateDiskLabel("Архив 2026", format: .apfs).ok, "APFS Unicode label accepted")
        check(!validateDiskLabel("bad:name", format: .apfs).ok, "APFS colon rejected")

        // Relative dot directory names "." and ".." must be rejected on ALL filesystems
        for kind in DiskFormatKind.allCases {
            for dotName in [".", "..", " . ", " .. "] {
                check(!validateDiskLabel(dotName, format: kind).ok, "\(kind.rawValue) rejects relative label \(String(reflecting: dotName))")
            }
        }
        check(validateDiskLabel("Release 2.0", format: .ntfs).ok, "NTFS label containing internal dot still accepted")
        check(validateDiskLabel("Drive.1", format: .apfs).ok, "APFS label containing internal dot still accepted")

        // Scheme constraints
        check(allowedSchemes(for: .apfs, diskSize: 500_000_000_000) == [.gpt], "APFS allows GPT only")
        check(allowedSchemes(for: .ntfs, diskSize: 1_000_000_000_000) == [.gpt, .mbr], "1 TB NTFS allows GPT and MBR")
        check(allowedSchemes(for: .ntfs, diskSize: 5_000_000_000_000) == [.gpt], "5 TB NTFS restricts to GPT only")

        // Target safety rules
        let sibling = Volume(["DeviceIdentifier": "disk7s2", "VolumeName": "Linux", "Content": "Linux Filesystem", "Internal": false, "TotalSize": 999_666_221_056, "MediaSession": "100"], whole: "disk7")
        let goodTarget = FormatTarget(
            whole: "disk7",
            mediaName: "XS1000",
            totalSize: 1_000_204_886_016,
            mediaSession: "99",
            writableMedia: true,
            internalDisk: false,
            isPhysical: true,
            isStartup: false,
            siblings: [sibling]
        )
        check(validFormatTarget(goodTarget) == nil, "external writable physical target accepted")

        var badTarget = goodTarget; badTarget.internalDisk = true
        check(validFormatTarget(badTarget) != nil, "internal disk rejected for formatting")
        badTarget = goodTarget; badTarget.isPhysical = false
        check(validFormatTarget(badTarget) != nil, "virtual disk image rejected in production format target")
        badTarget = goodTarget; badTarget.isStartup = true
        check(validFormatTarget(badTarget) != nil, "startup physical disk rejected")
        badTarget = goodTarget; badTarget.writableMedia = false
        check(validFormatTarget(badTarget) != nil, "read-only media rejected")
        badTarget = goodTarget; badTarget.whole = "disk7s2"
        check(validFormatTarget(badTarget) != nil, "partition identifier rejected as format target")
        var sysSibling = sibling; sysSibling.mount = "/"
        badTarget = goodTarget; badTarget.siblings = [sysSibling]
        check(validFormatTarget(badTarget) != nil, "disk carrying root mount rejected")

        // osascript fallback & helper-authorization argument hardening ('--' delimiter after -e script)
        let plan = FormatPlan(target: goodTarget, format: .ntfs, scheme: .gpt, label: "MountBridgeData")
        let osaArgs = buildOsascriptFormatArguments(plan, paths: ("/path/format-disk.sh", "/path/mkntfs", "/path/ntfs-preflight"))
        check(osaArgs.count >= 4 && osaArgs[0] == "-e" && osaArgs[2] == "--" && osaArgs[3] == "/path/format-disk.sh", "osascript fallback includes '--' delimiter before script argv")
        let authArgs = buildOsascriptFormatAuthArguments(plan, script: "/path/format-disk.sh", uid: 501)
        check(authArgs.count == 12 && authArgs[2] == "--" && authArgs[3] == "/path/format-disk.sh" && authArgs[4] == "--authorize-helper" && authArgs[5] == "501" && authArgs[6] == "disk7", "osascript helper-auth includes '--' delimiter and --authorize-helper UID")

        // Helper-first NTFS formatting routing (no osascript when Developer ID helper v10 is running)
        let helperLog = FileManager.default.temporaryDirectory.appendingPathComponent("mountbridge-helper-format-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: helperLog) }
        var capturedRequest: Request?
        let helperOK = runHelperNTFSFormat(plan, log: helperLog, call: { req, _ in
            capturedRequest = req
            return Reply(ok: true, message: "MOUNTBRIDGE_FORMAT_OK part=disk7s2 scheme=GPT label=MountBridgeData", protocolVersion: ntfsProtocolVersion, code: ReplyCode.ok)
        }, progress: { _ in })
        check(helperOK.attempted && !helperOK.needsAdminAuth && helperOK.result.code == 0 && capturedRequest?.action == "format" && capturedRequest?.formatLabel == "MountBridgeData" && capturedRequest?.formatScheme == "GPT", "helper-first NTFS format succeeds via MountBridgeHelper without osascript")

        let helperNeedsAuth = runHelperNTFSFormat(plan, log: helperLog, call: { _, _ in
            Reply(ok: false, message: "admin required", protocolVersion: ntfsProtocolVersion, notStarted: true, code: ReplyCode.notStarted)
        }, progress: { _ in })
        check(!helperNeedsAuth.attempted && helperNeedsAuth.needsAdminAuth, "running ad-hoc helper v10 triggers single-use admin authorization ticket flow")

        let helperNotRunning = runHelperNTFSFormat(plan, log: helperLog, call: { _, _ in
            Reply(ok: false, message: "not started", notStarted: true, code: ReplyCode.notStarted)
        }, progress: { _ in })
        check(!helperNotRunning.attempted && !helperNotRunning.needsAdminAuth, "stopped helper cleanly falls back to standalone osascript path")

        let helperLegacyV5 = runHelperNTFSFormat(plan, log: helperLog, call: { _, _ in
            Reply(ok: false, message: "old helper", protocolVersion: 5)
        }, progress: { _ in })
        check(!helperLegacyV5.attempted && !helperLegacyV5.needsAdminAuth, "legacy protocol v5 helper cleanly falls back to standalone osascript path")

        let helperFDA = runHelperNTFSFormat(plan, log: helperLog, call: { _, _ in
            Reply(ok: false, message: "Full Disk Access required", protocolVersion: ntfsProtocolVersion, permissionRequired: true, code: ReplyCode.permissionRequired)
        }, progress: { _ in })
        check(helperFDA.attempted && !helperFDA.needsAdminAuth && formatPermissionDenied(helperFDA.result) && formatPermissionTargetsHelper(helperFDA.result), "helper FDA denial surfaces service permission guidance without falling back to osascript")

        // Parsing & cancel helpers
        let validHexToken = String(repeating: "0a", count: 32)
        check(parseFormatAuthToken("info\nMOUNTBRIDGE_FORMAT_AUTH token=\(validHexToken)\n") == validHexToken, "format authorization token parsed cleanly")
        check(parseFormatAuthToken("MOUNTBRIDGE_FORMAT_AUTH token=short") == nil, "invalid format authorization token rejected")
        check(parseFormattedPartition("hello\nMOUNTBRIDGE_FORMAT_OK part=disk7s2 scheme=GPT label=MountBridgeData\n") == "disk7s2", "formatted partition parsed cleanly")
        check(parseFormattedPartition("line1\rMOUNTBRIDGE_FORMAT_OK part=disk7s2 scheme=GPT label=MountBridgeData\r") == "disk7s2", "formatted partition parsed cleanly with CR line endings")
        check(parseFormattedPartition("MOUNTBRIDGE_FORMAT_OK part=../bad") == nil, "malformed partition token ignored")
        check(formatCancelledByUser(CommandResult(code: 1, text: "execution error: User canceled. (-128)")), "AppleScript user cancel detected")
        check(!formatCancelledByUser(CommandResult(code: 1, text: "Resource busy")), "busy error not mistaken for cancel")

        // Orchestration safety tests (injected environment, zero real disk access)
        var ntfsCalls = 0, nativeCalls = 0, unmountCalls = 0
        var liveTarget: FormatTarget? = goodTarget
        var hasReceipt = false
        var unmountReply = Reply(ok: true, message: "unmounted")
        var ntfsResult = CommandResult(code: 0, text: "MOUNTBRIDGE_FORMAT_OK part=disk7s2 scheme=GPT label=MountBridgeData\n")

        func makeEnv() -> FormatEnvironment {
            FormatEnvironment(
                validateTarget: { _ in liveTarget },
                unmountLocalNTFS: { _ in unmountCalls += 1; return unmountReply },
                hasLocalNTFSReceipt: { _ in hasReceipt },
                runNativeErase: { _, _, _ in nativeCalls += 1; return CommandResult(code: 0, text: "Finished erase") },
                runPrivilegedNTFSFormat: { _, _, _ in ntfsCalls += 1; return ntfsResult },
                makeLog: { URL(fileURLWithPath: "/tmp/mountbridge-format-test-\($0)-\(UUID().uuidString).log") }
            )
        }

        let noAck = performDiskFormat(plan, confirmedDiskID: "disk7", acknowledged: false, environment: makeEnv()) { _ in }
        check(!noAck.ok && ntfsCalls == 0, "unacknowledged format refused")

        let wrongID = performDiskFormat(plan, confirmedDiskID: "disk6", acknowledged: true, environment: makeEnv()) { _ in }
        check(!wrongID.ok && ntfsCalls == 0, "wrong disk confirmation ID refused")

        var swapped = goodTarget; swapped.mediaSession = "100"
        liveTarget = swapped
        let swapRes = performDiskFormat(plan, confirmedDiskID: "disk7", acknowledged: true, environment: makeEnv()) { _ in }
        check(!swapRes.ok && ntfsCalls == 0, "swapped disk session stops format")
        liveTarget = goodTarget

        hasReceipt = true
        unmountReply = Reply(ok: false, message: "Resource busy", retryable: true)
        let busyRes = performDiskFormat(plan, confirmedDiskID: "disk7", acknowledged: true, environment: makeEnv()) { _ in }
        check(!busyRes.ok && unmountCalls == 1 && ntfsCalls == 0, "busy NTFS sibling prevents formatting without force unmount")

        unmountReply = Reply(ok: true, message: "unmounted")
        let okNTFS = performDiskFormat(plan, confirmedDiskID: "DISK7", acknowledged: true, environment: makeEnv()) { _ in }
        check(okNTFS.ok && okNTFS.formattedVolumeID == "disk7s2" && okNTFS.preflightPassed && ntfsCalls == 1 && nativeCalls == 0, "NTFS format succeeds and reports verified partition")

        ntfsResult = CommandResult(code: 1, text: "execution error: User canceled. (-128)")
        let cancelled = performDiskFormat(plan, confirmedDiskID: "disk7", acknowledged: true, environment: makeEnv()) { _ in }
        check(!cancelled.ok && cancelled.cancelled, "cancelled admin prompt reported cleanly")

        ntfsResult = CommandResult(code: 1, text: "MOUNTBRIDGE_FORMAT_FDA_REQUIRED: Operation not permitted")
        let fdaDenied = performDiskFormat(plan, confirmedDiskID: "disk7", acknowledged: true, environment: makeEnv()) { _ in }
        check(!fdaDenied.ok && fdaDenied.permissionRequired && !fdaDenied.permissionTargetService && !fdaDenied.cancelled, "standalone Full Disk Access denial surfaces app permission guidance")
        ntfsResult = CommandResult(code: 1, text: "MOUNTBRIDGE_FORMAT_HELPER_FDA_REQUIRED: Operation not permitted")
        let helperFdaDenied = performDiskFormat(plan, confirmedDiskID: "disk7", acknowledged: true, environment: makeEnv()) { _ in }
        check(!helperFdaDenied.ok && helperFdaDenied.permissionRequired && helperFdaDenied.permissionTargetService && !helperFdaDenied.cancelled, "helper Full Disk Access denial targets MountBridge NTFS service")
        check(formatPermissionDenied(CommandResult(code: 1, text: "Could not open /dev/disk7s2: Operation not permitted")), "raw device EPERM classified as permission denial")

        hasReceipt = false
        let exfatPlan = FormatPlan(target: goodTarget, format: .exfat, scheme: .gpt, label: "ArchiveEx")
        let okExfat = performDiskFormat(exfatPlan, confirmedDiskID: "disk7", acknowledged: true, environment: makeEnv()) { _ in }
        check(okExfat.ok && nativeCalls == 1, "native ExFAT format invokes diskutil path")

        var huge = goodTarget; huge.totalSize = 5_000_000_000_000
        liveTarget = huge
        let badMBR = performDiskFormat(FormatPlan(target: huge, format: .ntfs, scheme: .mbr, label: "big"), confirmedDiskID: "disk7", acknowledged: true, environment: makeEnv()) { _ in }
        check(!badMBR.ok, "MBR rejected on 5 TB disk")

        print("\(n) format tests passed")
    }
}
