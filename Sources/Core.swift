// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import DiskArbitration
import IOKit
import Darwin

let appVersionString: String =
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.1.2"
let appBundleIdentifier: String =
    Bundle.main.bundleIdentifier ?? "io.github.mountbridge.app"
let daemonPlistName: String =
    (Bundle.main.object(forInfoDictionaryKey: "MBHelperPlistName") as? String) ?? "io.github.mountbridge.helper.plist"

enum AppIdentity {
    static var version: String { appVersionString }
    static var displayVersion: String {
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !build.isEmpty else { return version }
        return "\(version) (\(build))"
    }
    static var bundleIdentifier: String { appBundleIdentifier }
    static var helperPlistName: String { daemonPlistName }
}

enum ReplyCode {
    static let ok = "ok"
    static let journalRecovered = "journalRecovered"
    static let journalProgress = "journalProgress"
    static let readOnlyFallback = "readOnlyFallback"
    static let driverDraining = "driverDraining"
    static let permissionRequired = "permissionRequired"
    static let notStarted = "notStarted"
    static let fusetMissing = "fusetMissing"
    static let busy = "busy"
    static let unsupported = "unsupported"
    static let cancelled = "cancelled"
    static let uncertain = "uncertain"
}

enum NTFSBackendKind {
    static let fskit = "fskit"
    static let localNFS = "mountbridge-nfsv3"
    static let fusetSystem = "fuset-system"
    static let fusetBundled = "fuset-bundled"
    static let none = "none"
}

func decodeUTF8Tail(_ data: Data) -> String {
    var slice = data[...]
    while let first = slice.first, (first & 0xC0) == 0x80 {
        slice = slice.dropFirst()
    }
    return String(decoding: slice, as: UTF8.self)
}

func createExclusiveFile(at url: URL, mode: mode_t = 0o600) -> Int32 {
    Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
}

struct CommandResult {
    var code: Int32
    var text: String
    var timedOut: Bool = false
    var busy: Bool = false
}

func runData(
    _ path: String,
    _ args: [String],
    timeout: Double = 25,
    maxBytes: Int = 4_194_304,
    readTail: Bool = false
) -> (code: Int32, data: Data, timedOut: Bool) {
    let tempDir = FileManager.default.temporaryDirectory
    var fileURL: URL?
    var writeFD: Int32 = -1
    for _ in 0..<8 {
        let candidate = tempDir.appendingPathComponent("mountbridge-\(UUID().uuidString)")
        let fd = createExclusiveFile(at: candidate, mode: 0o600)
        if fd >= 0 {
            fileURL = candidate
            writeFD = fd
            break
        }
        if errno != EEXIST {
            return (-1, Data(), false)
        }
    }
    guard let url = fileURL, writeFD >= 0 else {
        return (-1, Data(), false)
    }

    let handle = FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
    defer {
        try? handle.close()
        _ = Darwin.unlink(url.path)
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "HOME": NSHomeDirectory(),
    ]
    process.standardOutput = handle
    process.standardError = handle

    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }

    do {
        try process.run()
    } catch {
        return (-1, Data(error.localizedDescription.utf8), false)
    }

    let expired = done.wait(timeout: .now() + timeout) == .timedOut
    if expired {
        process.terminate()
        if done.wait(timeout: .now() + 2) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 2)
        }
    }

    let readFD = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    var data = Data()
    if readFD >= 0 {
        let reader = FileHandle(fileDescriptor: readFD, closeOnDealloc: true)
        if readTail, maxBytes > 0, let endOffset = try? reader.seekToEnd() {
            let startOffset = endOffset > UInt64(maxBytes) ? (endOffset - UInt64(maxBytes)) : 0
            try? reader.seek(toOffset: startOffset)
        }
        data = (try? reader.read(upToCount: maxBytes)) ?? Data()
        try? reader.close()
    }
    return (expired ? -2 : process.terminationStatus, data, expired)
}

func run(_ path: String, _ args: [String], timeout: Double = 25) -> CommandResult {
    let result = runData(path, args, timeout: timeout, maxBytes: 131_072, readTail: true)
    return CommandResult(code: result.code, text: decodeUTF8Tail(result.data), timedOut: result.timedOut)
}

func plist(_ args: [String], timeout: Double = 25) -> [String: Any]? {
    let result = runData("/usr/sbin/diskutil", args, timeout: timeout, maxBytes: 4_194_304)
    guard result.code == 0, !result.data.isEmpty else { return nil }
    return (try? PropertyListSerialization.propertyList(from: result.data, format: nil)) as? [String: Any]
}

func validDevice(_ s: String) -> Bool {
    s.range(of: "^disk[0-9]+(s[0-9]+)*\\z", options: .regularExpression) != nil
}

func validWholeDisk(_ s: String) -> Bool {
    s.range(of: "^disk[0-9]+\\z", options: .regularExpression) != nil
}

func wholeDiskKey(for device: String) -> String {
    let cleaned = device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : device
    if let range = cleaned.range(of: "^disk[0-9]+", options: .regularExpression) {
        return String(cleaned[range])
    }
    return cleaned
}

/// Extracts a validated BSD disk identifier (e.g. `disk12s1`) from either a traditional
/// `/dev/disk...` mount source or a macOS 14/15/26 LiveFS/FSKit mount source URI such as
/// `exfat://disk12s1/VOLUME`, `fat://disk12s1`, `msdos://disk12s1`, `ntfs://disk12s1`,
/// or `fskit://disk12s1`.
func bsdDeviceFromMountSource(_ source: String) -> String? {
    if source.hasPrefix("/dev/") {
        let candidate = String(source.dropFirst(5))
        return validDevice(candidate) ? candidate : nil
    }
    guard let schemeRange = source.range(
        of: "^(?:exfat|fat|msdos|ntfs|fskit)://",
        options: .regularExpression
    ) else {
        return nil
    }
    let remainder = source[schemeRange.upperBound...]
    let devicePart: Substring
    if let slashIndex = remainder.firstIndex(of: "/") {
        devicePart = remainder[..<slashIndex]
    } else {
        devicePart = remainder
    }
    let candidate = String(devicePart)
    return validDevice(candidate) ? candidate : nil
}

/// Read cached Disk Arbitration metadata instead of opening raw devices through
/// diskutil info. This avoids TCC prompts and I/O on sleeping disks during discovery.
func diskDescription(_ id: String, mounted: [MountedFilesystem]? = nil) -> [String: Any]? {
    guard validDevice(id),
          let session = DASessionCreate(kCFAllocatorDefault),
          let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, id),
          let raw = DADiskCopyDescription(disk) else {
        return nil
    }
    let dict = raw as NSDictionary
    var mediaSession: UInt64 = 0
    let media = DADiskCopyIOMedia(disk)
    if media != 0 {
        _ = IORegistryEntryGetRegistryEntryID(media, &mediaSession)
        IOObjectRelease(media)
    }

    func text(_ key: CFString) -> String {
        dict[key] as? String ?? ""
    }

    func uuid(_ key: CFString) -> String {
        guard let value = dict[key] else { return "" }
        if CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() {
            return CFUUIDCreateString(kCFAllocatorDefault, (value as! CFUUID)) as String
        }
        return value as? String ?? ""
    }

    let snapshot = mounted ?? mountedFilesystems()
    let associated = snapshot.first { bsdDeviceFromMountSource($0.source) == id }
    let mount = associated?.path ?? (dict[kDADiskDescriptionVolumePathKey] as? URL)?.path ?? ""

    var writable = false
    var accessKnown = false
    var totalCapacity: Int64 = 0
    var availableSpace: Int64 = 0
    if !mount.isEmpty, let record = snapshot.first(where: { $0.path == mount }) {
        accessKnown = true
        writable = record.writable
        totalCapacity = record.totalBytes
        availableSpace = record.availableBytes
    }

    let protocolName = text(kDADiskDescriptionDeviceProtocolKey)
    var result: [String: Any] = [
        "DeviceIdentifier": id,
        "MediaSession": String(mediaSession),
        "VolumeName": text(kDADiskDescriptionVolumeNameKey),
        "MediaName": text(kDADiskDescriptionMediaNameKey),
        "FilesystemType": associated?.kind ?? text(kDADiskDescriptionVolumeKindKey),
        "Content": text(kDADiskDescriptionMediaContentKey),
        "MountPoint": mount,
        "VolumeUUID": uuid(kDADiskDescriptionVolumeUUIDKey),
        "DiskUUID": uuid(kDADiskDescriptionMediaUUIDKey),
        "TotalSize": dict[kDADiskDescriptionMediaSizeKey] as? NSNumber ?? 0,
        "Internal": dict[kDADiskDescriptionDeviceInternalKey] as? Bool ?? true,
        "DeviceTreePath": text(kDADiskDescriptionDevicePathKey),
        "DeviceProtocol": protocolName,
        "WritableVolume": writable,
        "MountAccessKnown": accessKnown,
        "WritableMedia": dict[kDADiskDescriptionMediaWritableKey] as? Bool ?? false,
        "VirtualOrPhysical": physicalDiskProtocol(protocolName) ? "Physical" : "Virtual",
        "Locked": false,
    ]
    if totalCapacity > 0 {
        result["TotalCapacity"] = NSNumber(value: totalCapacity)
        result["AvailableSpace"] = NSNumber(value: availableSpace)
    }

    let rawVolume = Volume(result, whole: id)
    // Report a conflict even if the old export is stale. Never inherit its
    // path, permissions, or capacity from a UUID match alone.
    if hasDiskPilotExport(rawVolume, mounted: snapshot) {
        result["DiskPilotExport"] = true
    }
    if rawVolume.size > 0, mediaSession != 0,
       let receipt = localNTFSReceipt(id),
       receipt.identity == rawVolume.identity,
       isValidNTFSMountPath(receipt.path, for: rawVolume),
       let record = snapshot.first(where: { localNTFSRecord($0, path: receipt.path) && $0.source == receipt.source }) {
        result["MountPoint"] = record.path
        result["MountAccessKnown"] = true
        result["WritableVolume"] = record.writable
        result["FilesystemType"] = "ntfs"
        // Read only kernel state, and only for an exact, receipt-matched export.
        // Keep the access mode and mount intact for ordinary drain and ejection.
        if let unavailable = nfsNotResponding(record) {
            result["NFSNotResponding"] = unavailable
        }
        if record.totalBytes > 0 {
            result["TotalCapacity"] = NSNumber(value: record.totalBytes)
            result["AvailableSpace"] = NSNumber(value: record.availableBytes)
        }
    }
    return result
}

struct Volume: Identifiable, Codable, Equatable {
    var id: String
    var whole: String
    var name: String
    var fs: String
    var content: String
    var mount: String
    var uuid: String
    var size: Int64
    var readOnly: Bool
    var locked: Bool
    var internalDisk: Bool
    var devicePath: String
    var accessKnown: Bool
    var mediaSession: String
    var mediaName: String = ""
    var partitionScheme: String = ""
    var totalCapacity: Int64? = nil
    var availableSpace: Int64? = nil
    var unpartitionedPlaceholder: Bool = false
    var diskPilotExport: Bool? = nil
    var nfsUnavailable: Bool? = nil
    var hasConnectionIssue: Bool {
        mounted && ntfs && !hasLegacyExport && nfsUnavailable == true
    }
    var connectionAdvice: String? {
        guard hasConnectionIssue else { return nil }
        return L("ui.ntfs.no_response", "macOS received no reply from this volume. Pause transfers and save open documents to your Mac.")
    }
    var hasLegacyExport: Bool { diskPilotExport == true }
    var canMount: Bool { supported && !locked && !hasLegacyExport }

    var ntfs: Bool {
        ["ntfs", "mbntfs"].contains(fs.lowercased()) || (fs.lowercased().contains("macfuse") && mount.hasPrefix("/Volumes/MountBridge-"))
    }

    var native: Bool {
        ["exfat", "msdos", "hfs", "apfs", "ntfs"].contains(fs.lowercased())
    }

    var label: String {
        if unpartitionedPlaceholder {
            return L("volume.no_data_partitions", "No data partitions")
        }
        if ntfs {
            return "NTFS"
        }
        if fs.isEmpty {
            if content.contains("Linux") {
                return L("volume.linux_driver_needed", "Linux · driver required")
            }
            return L("volume.format_unrecognized", "Unrecognized format")
        }
        if fs.uppercased() == "EXFAT" {
            return "exFAT"
        }
        return fs.uppercased()
    }

    var schemeLabel: String {
        switch partitionScheme {
        case "GUID_partition_scheme": return "GPT"
        case "FDisk_partition_scheme": return "MBR"
        case "Apple_partition_scheme": return "APM"
        default: return ""
        }
    }

    var usedSpace: Int64? {
        guard let total = totalCapacity, let avail = availableSpace, total > 0, avail >= 0, avail <= total else {
            return nil
        }
        return total - avail
    }

    var usageFraction: Double? {
        guard let total = totalCapacity, let used = usedSpace, total > 0 else {
            return nil
        }
        return min(1, max(0, Double(used) / Double(total)))
    }

    var supported: Bool {
        !unpartitionedPlaceholder && (native || ntfs || mounted)
    }

    var identity: String {
        "\(id)|\(uuid)|\(devicePath)|\(mediaSession)"
    }

    var mounted: Bool {
        !mount.isEmpty
    }

    var accessLabel: String {
        if hasLegacyExport {
            return mounted && accessKnown && readOnly ? "DiskPilot · " + L("access.read_only", "Read-Only") : "DiskPilot"
        }
        if hasConnectionIssue { return L("ui.access.not_responding", "No Response") }
        if locked { return L("access.locked", "Locked") }
        if !mounted { return L("access.unmounted", "Not Mounted") }
        if !accessKnown { return L("access.checking", "Checking Access") }
        return readOnly ? L("access.read_only", "Read-Only") : L("access.read_write", "Read & Write")
    }

    init(_ d: [String: Any], whole: String) {
        id = d["DeviceIdentifier"] as? String ?? ""
        self.whole = whole
        let candidateName = d["VolumeName"] as? String ?? d["MediaName"] as? String ?? id
        name = candidateName.isEmpty ? id : candidateName
        fs = d["FilesystemType"] as? String ?? ""
        content = d["Content"] as? String ?? ""
        mount = d["MountPoint"] as? String ?? ""
        let volUUID = d["VolumeUUID"] as? String ?? ""
        uuid = volUUID.isEmpty ? (d["DiskUUID"] as? String ?? "") : volUUID
        size = (d["TotalSize"] as? NSNumber)?.int64Value ?? (d["DiskSize"] as? NSNumber)?.int64Value ?? 0
        readOnly = !(d["WritableVolume"] as? Bool ?? false)
        diskPilotExport = d["DiskPilotExport"] as? Bool
        nfsUnavailable = d["NFSNotResponding"] as? Bool
        locked = d["Locked"] as? Bool ?? false
        accessKnown = d["MountAccessKnown"] as? Bool ?? false
        internalDisk = d["Internal"] as? Bool ?? true
        devicePath = d["DeviceTreePath"] as? String ?? ""
        mediaSession = d["MediaSession"] as? String ?? ""
        let wholeMedia = d["WholeMediaName"] as? String ?? ""
        let ownMedia = d["MediaName"] as? String ?? ""
        mediaName = wholeMedia.isEmpty ? ownMedia : wholeMedia
        partitionScheme = d["PartitionScheme"] as? String ?? ""
        totalCapacity = (d["TotalCapacity"] as? NSNumber)?.int64Value
        availableSpace = (d["AvailableSpace"] as? NSNumber)?.int64Value
        unpartitionedPlaceholder = d["UnpartitionedPlaceholder"] as? Bool ?? false

        if fs.lowercased().contains("macfuse"), mount.hasPrefix("/Volumes/MountBridge-") {
            var original = String(mount.dropFirst("/Volumes/MountBridge-".count))
            if original == "session-\(mediaSession)-\(id)", let session = UInt64(mediaSession), session > 0 {
                uuid = ""
            } else {
                let deviceSuffix = "-\(id)"
                if !id.isEmpty,
                   !original.hasPrefix("session-"),
                   original.hasSuffix(deviceSuffix),
                   original.count > deviceSuffix.count {
                    original = String(original.dropLast(deviceSuffix.count))
                }
                if original.count <= 64,
                   !original.isEmpty,
                   !original.hasPrefix("session-"),
                   original.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) {
                    uuid = original
                }
            }
        }
    }
}

func startupPhysicalDevices(_ trees: [[String: Any]]) -> Set<String> {
    var protected = Set<String>()
    for tree in trees {
        let volumes = tree["APFSVolumes"] as? [[String: Any]] ?? tree["Partitions"] as? [[String: Any]] ?? [tree]
        let isStartup = volumes.contains { volume in
            let mount = volume["MountPoint"] as? String ?? ""
            let snapshots = volume["MountedSnapshots"] as? [[String: Any]] ?? []
            return mount == "/"
                || mount.hasPrefix("/System/")
                || snapshots.contains { $0["SnapshotMountPoint"] as? String == "/" }
        }
        if isStartup {
            let stores = tree["APFSPhysicalStores"] as? [[String: Any]] ?? [tree]
            for store in stores {
                if let id = store["DeviceIdentifier"] as? String,
                   let range = id.range(of: "^disk[0-9]+", options: .regularExpression) {
                    protected.insert(String(id[range]))
                }
            }
        }
    }
    return protected
}

func apfsLockedStates(from apfsPlist: [String: Any]?) -> [String: Bool] {
    guard let containers = apfsPlist?["Containers"] as? [[String: Any]] else {
        return [:]
    }
    var states: [String: Bool] = [:]
    for container in containers {
        for volume in container["Volumes"] as? [[String: Any]] ?? [] {
            if let id = volume["DeviceIdentifier"] as? String,
               let locked = volume["Locked"] as? Bool {
                states[id] = locked
            }
        }
    }
    return states
}

/// Both discovery paths see a mix of GPT type GUIDs and diskutil names.
/// Metadata partitions must not become automatic NTFS targets, even when
/// macOS reports an ordinary filesystem on a recovery partition.
func isMetadataPartition(_ content: String) -> Bool {
    let kind = content.uppercased()
    return kind.contains("RECOVERY") || kind.contains("RESERVED") || [
        "EFI", "EFI SYSTEM PARTITION", "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
        "E3C9E316-0B5C-4DB8-817D-F92DF00215AE", "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC",
        "APPLE_PARTITION_MAP", "APPLE_DRIVER", "APPLE_DRIVER43", "APPLE_DRIVER_ATA",
        "APPLE_BOOT", "426F6F74-0000-11AA-AA11-00306543ECAC", "BIOS_BOOT",
        "21686148-6449-6E6F-744E-656564454649"
    ].contains(kind)
}

struct Inventory: Codable {
    var volumes: [Volume]
    var wholes: [String]
    var error: String?
    var mountsByWhole: [String: [String]] = [:]
    var notice: String? = nil

    static func read(timeout: Double = 25) -> Inventory {
        let registry = registryInventory()
        if let registry, !registry.partial {
            return registry.inventory
        }
        guard let all = plist(["list", "-plist"], timeout: timeout),
              let apfsRoots = all["AllDisksAndPartitions"] as? [[String: Any]] else {
            return registry?.inventory ?? Inventory(
                volumes: [],
                wholes: [],
                error: L("core.inventory.timeout", "macOS did not respond to the disk list request. Please refresh.")
            )
        }

        // Take a single MNT_NOWAIT snapshot for the entire inventory pass.
        let mounted = mountedFilesystems()
        var volumes: [Volume] = []
        var wholes: [String] = []
        let protected = startupPhysicalDevices(apfsRoots)
        var apfsLockMap: [String: Bool]? = nil

        for root in apfsRoots {
            guard let whole = root["DeviceIdentifier"] as? String,
                  validWholeDisk(whole),
                  root["OSInternal"] as? Bool != true,
                  root["APFSPhysicalStores"] == nil,
                  !protected.contains(whole),
                  let wi = diskDescription(whole, mounted: mounted),
                  wi["Internal"] as? Bool == false,
                  wi["VirtualOrPhysical"] as? String == "Physical",
                  wi["OSInternalMedia"] as? Bool != true else {
                continue
            }

            wholes.append(whole)
            let wholeMediaName = wi["MediaName"] as? String ?? ""
            let wholeScheme = root["Content"] as? String ?? (wi["Content"] as? String ?? "")
            let startCount = volumes.count
            let parts = root["Partitions"] as? [[String: Any]] ?? [root]

            for part in parts {
                guard let id = part["DeviceIdentifier"] as? String, validDevice(id) else { continue }
                let content = part["Content"] as? String ?? ""
                if isMetadataPartition(content) {
                    continue
                }
                if content == "Apple_APFS" {
                    if apfsLockMap == nil {
                        apfsLockMap = apfsLockedStates(from: plist(["apfs", "list", "-plist"], timeout: timeout))
                    }
                    for container in apfsRoots where ((container["APFSPhysicalStores"] as? [[String: Any]]) ?? []).contains(where: { $0["DeviceIdentifier"] as? String == id }) {
                        // Avoid mixed internal/external or multi-device APFS containers.
                        let stores = (container["APFSPhysicalStores"] as? [[String: Any]]) ?? []
                        guard stores.count == 1 else { continue }
                        for av in container["APFSVolumes"] as? [[String: Any]] ?? [] {
                            if let aid = av["DeviceIdentifier"] as? String,
                               var info = diskDescription(aid, mounted: mounted) {
                                let roles = av["Roles"] as? [String] ?? []
                                if roles.contains(where: { ["System", "Preboot", "Recovery", "VM", "Update"].contains($0) }) {
                                    continue
                                }
                                if let locked = apfsLockMap?[aid] ?? (av["Locked"] as? Bool) {
                                    info["Locked"] = locked
                                }
                                info["WholeMediaName"] = wholeMediaName
                                info["PartitionScheme"] = wholeScheme
                                volumes.append(Volume(info, whole: whole))
                            }
                        }
                    }
                } else if var info = diskDescription(id, mounted: mounted) {
                    info["Content"] = content
                    info["WholeMediaName"] = wholeMediaName
                    info["PartitionScheme"] = wholeScheme
                    volumes.append(Volume(info, whole: whole))
                }
            }

            if volumes.count == startCount {
                var placeholder = wi
                placeholder["DeviceIdentifier"] = whole
                placeholder["VolumeName"] = wholeMediaName.isEmpty ? whole : wholeMediaName
                placeholder["WholeMediaName"] = wholeMediaName
                placeholder["PartitionScheme"] = wholeScheme
                placeholder["FilesystemType"] = ""
                placeholder["MountPoint"] = ""
                placeholder["UnpartitionedPlaceholder"] = true
                let volume = Volume(placeholder, whole: whole)
                if !volume.internalDisk {
                    volumes.append(volume)
                }
            }
        }

        let mounts = Dictionary(uniqueKeysWithValues: wholes.map {
            ($0, physicalMountPaths($0, trees: apfsRoots, records: mounted))
        })
        return Inventory(
            volumes: volumes.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending },
            wholes: wholes,
            error: nil,
            mountsByWhole: mounts
        )
    }
}

func physicalMountPaths(_ whole: String, trees: [[String: Any]], records: [MountedFilesystem]) -> [String] {
    var related = Set<String>()
    for tree in trees {
        let stores = tree["APFSPhysicalStores"] as? [[String: Any]] ?? []
        if stores.contains(where: { ($0["DeviceIdentifier"] as? String)?.hasPrefix(whole + "s") == true }) {
            for volume in tree["APFSVolumes"] as? [[String: Any]] ?? [] {
                if let id = volume["DeviceIdentifier"] as? String {
                    related.insert(id)
                }
            }
        }
    }
    return records.filter { record in
        guard let dev = bsdDeviceFromMountSource(record.source) else { return false }
        return dev == whole
            || dev.hasPrefix(whole + "s")
            || related.contains { dev == $0 || dev.hasPrefix($0 + "s") }
    }.map(\.path)
}

func sameVolume(_ v: Volume) -> Volume? {
    guard let d = diskDescription(v.id) else { return nil }
    let now = Volume(d, whole: v.whole)
    guard now.identity == v.identity,
          !now.internalDisk,
          now.mount != "/",
          !now.mount.hasPrefix("/System/") else {
        return nil
    }
    return now
}

enum BlockerCategory: String, Codable, Equatable {
    case systemHelper
    case background
    case regularApp
    case systemDaemon
    case protected
}

struct BlockingProcess: Codable, Equatable, Identifiable {
    var pid: Int32
    var startSec: UInt64
    var startUsec: UInt64
    var uid: UInt32
    var name: String
    var bundleID: String? = nil
    var isWriting: Bool = false
    var isCWDOnly: Bool = false
    var category: BlockerCategory = .background
    var executableOnDisk: Bool = false

    var id: String { "\(pid)-\(startSec)-\(startUsec)" }

    var canGentleStop: Bool {
        category == .systemHelper || category == .background || category == .regularApp
    }

    var canForceStop: Bool {
        canGentleStop && uid != 0 && uid == getuid() && startSec > 0 && !isWriting
    }
}

struct Reply: Codable {
    var ok: Bool
    var message: String
    var protocolVersion: Int? = nil
    var retryable: Bool? = nil
    var uncertain: Bool? = nil
    var notStarted: Bool? = nil
    var permissionRequired: Bool? = nil
    var code: String? = nil
    var backendKind: String? = nil
    var blockers: [BlockingProcess]? = nil
}

func explain(_ r: CommandResult) -> String {
    if r.timedOut {
        return L(
            "core.explain.timeout",
            "Timed out waiting for macOS. The operation may still be running in the background. Refresh the list and do not unplug the drive yet."
        )
    }
    let lower = r.text.lowercased()
    if busyResult(r) {
        return L(
            "core.explain.busy",
            "Drive is busy. Wait for file transfers to finish and close files or apps using the drive, then try again. No force unmount was attempted.\n%@",
            String(r.text.suffix(1600))
        )
    }
    if lower.contains("hibernat") || lower.contains("unclean") || lower.contains("dirty") {
        return L(
            "core.explain.ntfs_dirty",
            "This NTFS volume was not cleanly closed by Windows or contains filesystem errors. Write access is blocked. Shut down Windows completely; if errors persist, back up your files and check the drive on Windows.\n%@",
            String(r.text.suffix(1600))
        )
    }
    let detail = String(r.text.suffix(2200)).trimmingCharacters(in: .whitespacesAndNewlines)
    if detail.isEmpty {
        return L("core.explain.failed_code", "Operation failed (code %d). Refresh the disk list.", r.code)
    }
    return detail
}

func validatedVolume(_ v: Volume) -> Volume? {
    let inventory = Inventory.read()
    guard inventory.error == nil, inventory.wholes.contains(v.whole) else { return nil }
    return inventory.volumes.first {
        $0.identity == v.identity
            && $0.whole == v.whole
            && !$0.internalDisk
            && $0.mount != "/"
            && !$0.mount.hasPrefix("/System/")
    }
}

func mountArguments(_ volume: Volume, readOnly: Bool) -> [String] {
    ["mount"] + (readOnly || volume.ntfs ? ["readOnly"] : []) + [volume.id]
}

// IOMedia and Disk Arbitration provide cached topology without StorageKit's
// synchronous scan of every disk. APFS/CoreStorage need the full topology path;
// exclude their entire physical disk from this conservative fallback.
struct RegistryMedium {
    var id: String
    var whole: Bool
    var content: String
}

func registryInventory() -> (inventory: Inventory, partial: Bool)? {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iterator) == KERN_SUCCESS else {
        return nil
    }
    defer { IOObjectRelease(iterator) }

    var media: [RegistryMedium] = []
    while true {
        let entry = IOIteratorNext(iterator)
        if entry == 0 { break }
        defer { IOObjectRelease(entry) }

        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }

        guard let id = property("BSD Name") as? String,
              validDevice(id),
              let whole = property("Whole") as? Bool else {
            continue
        }
        media.append(RegistryMedium(id: id, whole: whole, content: property("Content") as? String ?? ""))
    }

    let mounted = mountedFilesystems()
    return registryInventory(
        media: media,
        describe: { diskDescription($0, mounted: mounted) },
        records: mounted
    )
}

func registryInventory(
    media: [RegistryMedium],
    describe: (String) -> [String: Any]?,
    records: [MountedFilesystem]
) -> (inventory: Inventory, partial: Bool) {
    var volumes: [Volume] = []
    var wholes: [String] = []
    var partial = false
    let complex: Set<String> = [
        "Apple_APFS",
        "7C3457EF-0000-11AA-AA11-00306543ECAC",
        "Apple_CoreStorage",
        "53746F72-6167-11AA-AA11-00306543ECAC",
    ]

    // A recycled device name can be visible twice during hotplug. Defer
    // ambiguous trees instead of merging siblings or emitting duplicate IDs.
    let occurrences = Dictionary(grouping: media, by: \.id)
    for root in media where root.whole && validWholeDisk(root.id) {
        guard occurrences[root.id]?.count == 1 else { partial = true; continue }
        guard let whole = describe(root.id),
              whole["Internal"] as? Bool == false,
              whole["VirtualOrPhysical"] as? String == "Physical" else {
            continue
        }

        let parts = media.filter { !$0.whole && $0.id.hasPrefix(root.id + "s") }
        guard parts.allSatisfy({ validDevice($0.id) && occurrences[$0.id]?.count == 1 }) else {
            partial = true
            continue
        }
        let items = parts.isEmpty ? [root] : parts
        guard !([root] + parts).contains(where: { complex.contains($0.content) }) else {
            partial = true
            continue
        }
        guard !records.contains(where: { record in
            guard record.path == "/" || record.path.hasPrefix("/System/"),
                  let dev = bsdDeviceFromMountSource(record.source) else {
                return false
            }
            return dev == root.id || dev.hasPrefix(root.id + "s")
        }) else {
            continue
        }

        // No APFS filesystem or unknown synthetic relationship may enter through
        // a stale partition hint. An absent description postpones the whole disk.
        let descriptions = items.map { describe($0.id) }
        guard zip(items, descriptions).allSatisfy({ medium, info in
            info?["DeviceIdentifier"] as? String == medium.id
        }) else {
            partial = true
            continue
        }
        guard !descriptions.contains(where: { ($0?["FilesystemType"] as? String) == "apfs" }) else {
            partial = true
            continue
        }
        guard parts.isEmpty || ["FDisk_partition_scheme", "GUID_partition_scheme", "Apple_partition_scheme"].contains(root.content) else {
            partial = true
            continue
        }

        wholes.append(root.id)
        let wholeMediaName = whole["MediaName"] as? String ?? ""
        let wholeScheme = root.content
        let startCount = volumes.count

        for (part, info) in zip(items, descriptions) {
            var dict = info!
            if isMetadataPartition(part.content) {
                continue
            }
            let partFS = dict["FilesystemType"] as? String ?? ""
            let partMount = dict["MountPoint"] as? String ?? ""
            if parts.isEmpty && partFS.isEmpty && partMount.isEmpty {
                continue
            }
            dict["Content"] = part.content == "0FC63DAF-8483-4772-8E79-3D69D8477DE4" ? "Linux Filesystem" : part.content
            dict["WholeMediaName"] = wholeMediaName
            dict["PartitionScheme"] = wholeScheme
            let volume = Volume(dict, whole: root.id)
            guard !volume.internalDisk, volume.mount != "/", !volume.mount.hasPrefix("/System/") else {
                continue
            }
            volumes.append(volume)
        }

        if volumes.count == startCount {
            var placeholder = whole
            placeholder["DeviceIdentifier"] = root.id
            placeholder["VolumeName"] = wholeMediaName.isEmpty ? root.id : wholeMediaName
            placeholder["WholeMediaName"] = wholeMediaName
            placeholder["PartitionScheme"] = wholeScheme
            placeholder["FilesystemType"] = ""
            placeholder["MountPoint"] = ""
            placeholder["UnpartitionedPlaceholder"] = true
            let volume = Volume(placeholder, whole: root.id)
            if !volume.internalDisk {
                volumes.append(volume)
            }
        }
    }

    let paths = Dictionary(uniqueKeysWithValues: wholes.map {
        ($0, physicalMountPaths($0, trees: [], records: records))
    })
    let notice = partial
        ? L("core.inventory.partial_notice", "macOS is still settling some disks. APFS and ambiguous configurations are temporarily excluded from operations.")
        : nil
    return (
        Inventory(
            volumes: volumes.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending },
            wholes: wholes,
            error: nil,
            mountsByWhole: paths,
            notice: notice
        ),
        partial
    )
}

private final class DAUnmountRequest {
    let done = DispatchSemaphore(value: 0)
    var result = CommandResult(code: 0, text: "")
    let session: DASession
    let queue = DispatchQueue(label: "io.github.mountbridge.unmount")

    init(_ session: DASession) {
        self.session = session
    }
}

func unmountWithArbitration(_ id: String, timeout: Double) -> CommandResult {
    guard validDevice(id),
          let session = DASessionCreate(kCFAllocatorDefault),
          let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, id) else {
        return CommandResult(code: 1, text: L("core.da.unavailable", "Device unavailable"))
    }
    let request = DAUnmountRequest(session)
    DASessionSetDispatchQueue(session, request.queue)

    // The callback owns its context until completion, including after a timeout.
    // Never force an unmount and never reuse a late result for another request.
    let context = Unmanaged.passRetained(request).toOpaque()
    DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), { _, dissenter, context in
        guard let context else { return }
        let request = Unmanaged<DAUnmountRequest>.fromOpaque(context).takeRetainedValue()
        if let dissenter {
            let code = DADissenterGetStatus(dissenter)
            let detail = (DADissenterGetStatusString(dissenter) as String? ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isBusy = (code == kDAReturnBusy || code == Int32(0xC000 | EBUSY))
            let message = isBusy
                ? L("core.da.busy", "The drive is in use. %@", detail).trimmingCharacters(in: .whitespacesAndNewlines)
                : L("core.da.error", "System disk error (%d): %@", code, detail).trimmingCharacters(in: .whitespacesAndNewlines)
            request.result = CommandResult(
                code: code,
                text: message,
                busy: isBusy
            )
        }
        DASessionSetDispatchQueue(request.session, nil)
        request.done.signal()
    }, context)

    if request.done.wait(timeout: .now() + timeout) == .timedOut {
        return CommandResult(
            code: -2,
            text: L("core.da.unconfirmed", "macOS has not confirmed unmount yet"),
            timedOut: true
        )
    }
    return request.result
}

func physicalDiskProtocol(_ value: String) -> Bool {
    ["USB", "FireWire", "Thunderbolt", "PCI-Express", "SATA", "ATA", "SD Card", "Secure Digital", "NVMe"].contains(value)
}
