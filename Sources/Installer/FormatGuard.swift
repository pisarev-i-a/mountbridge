// SPDX-License-Identifier: GPL-3.0-or-later
// Metadata and raw access checks only. No erase, unmount, or file writes.
import Darwin
import Foundation
import IOKit
import Security

private typealias Disk = [String: Any]

private func diskutil(_ arguments: [String]) throws -> Disk {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
    task.arguments = arguments
    let pipe = Pipe()
    task.standardOutput = pipe
    try task.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0,
          let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? Disk else {
        throw SetupFailure("Cannot verify disk metadata.")
    }
    return result
}

private func wholeID(_ value: String) -> Bool {
    value.range(of: #"^disk[0-9]+\z"#, options: .regularExpression) != nil
}

private func protectsSystemVolume(_ volume: Disk) -> Bool {
    let mount = volume["MountPoint"] as? String ?? ""
    let snapshots = volume["MountedSnapshots"] as? [Disk] ?? []
    return mount == "/" || mount.hasPrefix("/System/") ||
        snapshots.contains { $0["SnapshotMountPoint"] as? String == "/" }
}

struct FormatGuard {
    let arguments: [String]
    private var whole: String { arguments[0] }
    private var device: String { "/dev/" + whole }
    private var test: Bool { arguments[6] == "1" }
    private var action: String { arguments[7] }

    private func checkSession() throws {
        guard let expected = UInt64(arguments[5]), expected > 0,
              let matching = IOBSDNameMatching(kIOMainPortDefault, 0, whole) else {
            throw SetupFailure("Missing disk session identifier.")
        }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { throw SetupFailure("Media is no longer attached.") }
        defer { IOObjectRelease(media) }
        var actual: UInt64 = 0
        guard IOObjectConformsTo(media, "IOMedia") != 0,
              IORegistryEntryCreateCFProperty(media, "Whole" as CFString, nil, 0)?.takeRetainedValue() as? Bool == true,
              IORegistryEntryGetRegistryEntryID(media, &actual) == KERN_SUCCESS, actual == expected else {
            throw SetupFailure("Media session changed. Select the disk again.")
        }
    }

    private func checkExternal(_ disk: Disk, partition: Bool = false) throws {
        guard disk["Internal"] as? Bool == false, disk["OSInternal"] as? Bool != true,
              disk["OSInternalMedia"] as? Bool != true, disk["WritableMedia"] as? Bool == true,
              // diskutil often omits this field on slices. The parent and
              // its IOMedia session must already have passed strict validation.
              (partition && disk["VirtualOrPhysical"] == nil) ||
                disk["VirtualOrPhysical"] as? String == (test ? "Virtual" : "Physical") else {
            throw SetupFailure("Expected an external writable \(test ? "disk image" : "physical device").")
        }
    }

    // Never detach or erase any member of a multi-store APFS container.
    private func topology() throws -> (Disk, [String]) {
        guard let trees = try diskutil(["list", "-plist"])["AllDisksAndPartitions"] as? [Disk] else {
            throw SetupFailure("Cannot verify disk topology.")
        }
        var target: Disk?
        var containers = [String]()
        for tree in trees {
            guard let id = tree["DeviceIdentifier"] as? String else { throw SetupFailure("Missing disk identifier.") }
            let stores = tree["APFSPhysicalStores"] as? [Disk] ?? []
            let belongs = stores.contains { store in
                let name = store["DeviceIdentifier"] as? String ?? ""
                return name == whole || name.hasPrefix(whole + "s")
            }
            guard id == whole || belongs else { continue }
            let volumes = (tree["Partitions"] as? [Disk] ?? []) + (tree["APFSVolumes"] as? [Disk] ?? [])
            guard !protectsSystemVolume(tree), !volumes.contains(where: protectsSystemVolume) else {
                throw SetupFailure("System and startup drives are protected.")
            }
            if id == whole {
                guard target == nil else { throw SetupFailure("Ambiguous disk identifier.") }
                target = tree
            } else {
                guard wholeID(id), stores.count == 1 else { throw SetupFailure("Shared APFS storage is protected.") }
                containers.append(id)
            }
        }
        guard let target else { throw SetupFailure("Disk is no longer attached.") }
        return (target, containers)
    }

    private func stagedPartition(_ tree: Disk) throws -> String {
        let parts = (tree["Partitions"] as? [Disk] ?? []).filter { $0["Content"] as? String != "EFI" }
        guard tree["Content"] as? String == (arguments[2] == "GPT" ? "GUID_partition_scheme" : "FDisk_partition_scheme"),
              parts.count == 1, let part = parts[0]["DeviceIdentifier"] as? String,
              part.hasPrefix(whole + "s"), part.range(of: #"^disk[0-9]+s[0-9]+\z"#, options: .regularExpression) != nil else {
            throw SetupFailure("Unexpected disk layout after partitioning.")
        }
        let info = try diskutil(["info", "-plist", "/dev/" + part])
        try checkExternal(info, partition: true)
        guard info["ParentWholeDisk"] as? String == whole, info["DeviceIdentifier"] as? String == part,
              info["WholeDisk"] as? Bool == false, info["MountPoint"] as? String == "",
              info["FilesystemType"] as? String == "exfat",
              let size = (info["DeviceBlockSize"] as? NSNumber)?.int64Value, [512, 4096].contains(size),
              let offset = (info["PartitionMapPartitionOffset"] as? NSNumber)?.int64Value,
              offset > 0, offset % size == 0 else { throw SetupFailure("Unexpected staging partition or sector geometry.") }
        return "\(part) \(size) \(offset / size)"
    }

    func run() throws {
        let validActions = ["0", "1", "containers", "partition", "authorize"]
        guard wholeID(whole), ["GPT", "MBRFormat"].contains(arguments[2]),
              let size = Int64(arguments[3]), size > 0, arguments[2] != "MBRFormat" || size <= 2_199_023_255_552,
              arguments[6] == "0" || test, test == (geteuid() != 0),
              validActions.contains(action) else {
            throw SetupFailure("Invalid format target, mode, size or partition scheme.")
        }
        let label = arguments[1]
        guard !label.isEmpty, label == label.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.hasPrefix("-"), label != ".", label != "..", label.utf16.count <= 32,
              label.rangeOfCharacter(from: CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters)) == nil else {
            throw SetupFailure("Invalid NTFS volume label.")
        }

        try checkSession()
        let info = try diskutil(["info", "-plist", device])
        try checkExternal(info)
        guard info["WholeDisk"] as? Bool == true, info["DeviceIdentifier"] as? String == whole,
              (info["TotalSize"] as? NSNumber)?.int64Value == size,
              arguments[4].isEmpty || info["MediaName"] as? String == arguments[4] ||
                  info["IORegistryEntryName"] as? String == arguments[4] else {
            throw SetupFailure("Disk identity or size changed.")
        }
        let (tree, containers) = try topology()
        if action == "containers" {
            try checkSession()
            print(containers.joined(separator: " "))
            return
        }
        if action == "partition" {
            let result = try stagedPartition(tree)
            try checkSession()
            print(result)
            return
        }
        if action == "authorize" {
            guard arguments.count == 10,
                  let uid = UInt32(arguments[8]),
                  (test || uid >= 501) else {
                throw SetupFailure("Invalid format authorization parameters.")
            }
            let authDir = arguments[9]
            if !test {
                guard authDir == "/var/run/local.mountbridge/format-auth" else {
                    throw SetupFailure("Unexpected format authorization directory.")
                }
            }
            try checkSession()
            try writeAuthorizationTicket(uid: uid, authDir: authDir, size: size)
            return
        }
        let writable = action == "1"
        let fd = open(device, (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd >= 0 {
            close(fd)
        } else if errno == EPERM || errno == EACCES {
            throw SetupFailure("MOUNTBRIDGE_FORMAT_FDA_REQUIRED: direct device access denied. Enable Full Disk Access for MountBridge.")
        } else if writable || errno != EBUSY {
            throw SetupFailure("Unable to open disk for verification.")
        }
        try checkSession()
    }

    private func writeAuthorizationTicket(uid: UInt32, authDir: String, size: Int64) throws {
        let parentDir = (authDir as NSString).deletingLastPathComponent
        var parentStat = stat()
        guard lstat(parentDir, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              parentStat.st_uid == geteuid(),
              (parentStat.st_mode & 0o022) == 0 else {
            throw SetupFailure("Service runtime directory is unavailable or unsafe.")
        }

        var dirStat = stat()
        if lstat(authDir, &dirStat) != 0 {
            guard errno == ENOENT, mkdir(authDir, 0o700) == 0, lstat(authDir, &dirStat) == 0 else {
                throw SetupFailure("Cannot create format authorization directory.")
            }
        }
        guard (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == geteuid(),
              (dirStat.st_mode & 0o077) == 0 else {
            throw SetupFailure("Unsafe format authorization directory permissions.")
        }

        let dirFD = open(authDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw SetupFailure("Cannot open format authorization directory.")
        }
        defer { close(dirFD) }

        var openedDir = stat()
        guard fstat(dirFD, &openedDir) == 0,
              openedDir.st_dev == dirStat.st_dev,
              openedDir.st_ino == dirStat.st_ino,
              openedDir.st_uid == geteuid(),
              (openedDir.st_mode & 0o077) == 0 else {
            throw SetupFailure("Format authorization directory changed during setup.")
        }

        // Prune stale expired tickets so abandoned requests never accumulate.
        let now = Int64(Date().timeIntervalSince1970)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: authDir) {
            for entry in entries where entry.hasPrefix("token-") && entry.hasSuffix(".json") {
                var st = stat()
                if fstatat(dirFD, entry, &st, AT_SYMLINK_NOFOLLOW) == 0,
                   (st.st_mode & S_IFMT) == S_IFREG,
                   now - Int64(st.st_mtimespec.tv_sec) > 120 {
                    _ = unlinkat(dirFD, entry, 0)
                }
            }
        }

        var randomBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes) == errSecSuccess else {
            throw SetupFailure("Could not generate format authorization token.")
        }
        let token = randomBytes.map { String(format: "%02x", $0) }.joined()

        let ticket: [String: Any] = [
            "token": token,
            "uid": uid,
            "whole": whole,
            "label": arguments[1],
            "scheme": arguments[2],
            "size": size,
            "mediaName": arguments[4],
            "mediaSession": arguments[5],
            "issuedAt": now,
            "expiresAt": now + 60,
        ]
        let payload = try JSONSerialization.data(withJSONObject: ticket, options: [.sortedKeys])

        let tmpName = ".tmp-\(getpid())-\(token.prefix(16))"
        let finalName = "token-\(token).json"
        let fd = openat(dirFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw SetupFailure("Could not create format authorization ticket.")
        }
        let wroteAll = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        let modeOK = wroteAll && (fchmod(fd, 0o600) == 0)
        let closeOK = (close(fd) == 0)
        guard modeOK && closeOK, renameat(dirFD, tmpName, dirFD, finalName) == 0 else {
            _ = unlinkat(dirFD, tmpName, 0)
            throw SetupFailure("Could not persist format authorization ticket.")
        }
        print("MOUNTBRIDGE_FORMAT_AUTH token=\(token)")
    }
}
