// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct Tests {
    static func main() {
        let savedLanguage = L10n.overrideLanguage
        defer { L10n.overrideLanguage = savedLanguage }
        L10n.overrideLanguage = .en

        var n = 0
        func check(_ condition: Bool, _ name: String) {
            guard condition else { fatalError("FAIL: " + name) }
            print("PASS: " + name)
            n += 1
        }

        // Device validation
        check(validDevice("disk12s1"), "partition device accepted")
        check(validDevice("disk3s1s1"), "APFS snapshot device parsed")
        for s in ["/dev/disk5", "disk5;touch /tmp/x", "disk5\n", "../disk5", "disk-1", ""] {
            check(!validDevice(s), "reject invalid device: \(String(reflecting: s))")
        }
        check(wholeDiskKey(for: "/dev/disk12s1") == "disk12", "wholeDiskKey strips /dev/ and partition suffix")

        // Localization (EN + RU + fallback + formatting)
        L10n.withLanguage(.en) {
            check(L("access.read_write", "Read & Write") == "Read & Write", "English localization returns English string")
            check(L("core.explain.failed_code", "Operation failed (code %d).", Int32(42)).contains("42"), "English format args substituted")
            check(L("nonexistent.custom.key", "Custom English Fallback") == "Custom English Fallback", "missing key uses clean fallback instead of raw key")
        }
        L10n.withLanguage(.ru) {
            check(L("access.read_write", "Read & Write") == "Чтение и запись", "Russian localization returns built-in Russian string without .app bundle")
            check(L("access.read_only", "Read-Only") == "Только чтение", "Russian read-only label works standalone")
            check(L("core.explain.failed_code", "Operation failed (code %d).", Int32(7)).contains("код 7"), "Russian format args substituted")
        }
        check(L10n.overrideLanguage == .en, "withLanguage restores previous language override")

        // Dynamic AppIdentity defaults
        check(!appVersionString.isEmpty && !appBundleIdentifier.isEmpty && daemonPlistName.hasSuffix(".plist"), "AppIdentity defaults populated dynamically")

        // Volume parsing & localization
        let base: [String: Any] = [
            "DeviceIdentifier": "disk12s1",
            "VolumeName": "HDD1",
            "FilesystemType": "exfat",
            "Content": "Windows_NTFS",
            "VolumeUUID": "abc",
            "MountAccessKnown": true,
            "WritableVolume": true,
            "Internal": false,
            "MountPoint": "/Volumes/HDD1",
            "DeviceTreePath": "usb1",
        ]
        let exfat = Volume(base, whole: "disk12")
        check(!exfat.ntfs && exfat.native, "MBR Windows_NTFS is correctly recognized as exFAT")
        check(!exfat.readOnly, "WritableVolume key correctly determines RW status")

        var d = base
        d["FilesystemType"] = "ntfs"
        d["WritableVolume"] = false
        let ntfs = Volume(d, whole: "disk12")
        check(ntfs.ntfs && ntfs.readOnly, "NTFS read-only recognition")

        d["FilesystemType"] = ""
        d["Content"] = "Linux Filesystem"
        d["MountPoint"] = ""
        let linux = Volume(d, whole: "disk12")
        check(!linux.supported && !linux.mounted, "Linux is not silently mounted using an unrelated driver")

        d = base
        d["VolumeUUID"] = "different"
        check(Volume(d, whole: "disk12").identity != exfat.identity, "replaced volume rejected by identity")
        d = base
        d["DeviceTreePath"] = "usb2"
        check(Volume(d, whole: "disk12").identity != exfat.identity, "different attachment path changes identity")
        check(Volume([:], whole: "").internalDisk, "missing internal flag fails closed")
        check(Volume([:], whole: "").readOnly, "missing writable flag fails closed")

        // Localized explain() in EN and RU
        check(explain(CommandResult(code: 1, text: "Resource busy")).contains("No force unmount was attempted"), "busy disk gets safe English advice")
        check(explain(CommandResult(code: -2, text: "", timedOut: true)).contains("still be running"), "timeout is reported as uncertain in English")
        L10n.withLanguage(.ru) {
            check(explain(CommandResult(code: 1, text: "Resource busy")).contains("Принудительное отключение не выполнялось"), "busy disk gets safe Russian advice")
            check(explain(CommandResult(code: -2, text: "", timedOut: true)).contains("могла продолжиться"), "timeout is reported as uncertain in Russian")
        }

        // Structured Reply Codable compatibility (v6 fields + v5 legacy JSON)
        let v6Reply = Reply(ok: true, message: "mounted", protocolVersion: ntfsProtocolVersion, code: ReplyCode.journalRecovered, backendKind: NTFSBackendKind.fusetSystem)
        let encoded = try! JSONEncoder().encode(v6Reply)
        let decoded = try! JSONDecoder().decode(Reply.self, from: encoded)
        check(decoded.code == ReplyCode.journalRecovered && decoded.backendKind == NTFSBackendKind.fusetSystem, "Reply encodes and decodes structured code and backendKind")
        let legacyJSON = Data(#"{"ok":true,"message":"ok","protocolVersion":5}"#.utf8)
        let legacyReply = try! JSONDecoder().decode(Reply.self, from: legacyJSON)
        check(legacyReply.ok && legacyReply.protocolVersion == 5 && legacyReply.code == nil && legacyReply.backendKind == nil, "Reply decodes legacy v5 payloads cleanly")

        // Subprocess execution & atomic temp file cleanup
        let r = run("/usr/bin/true", [])
        check(r.code == 0, "process success with atomic temp file")
        let timeout = run("/bin/sleep", ["2"], timeout: 0.1)
        check(timeout.timedOut, "subprocess timeout is bounded")

        // Startup physical device protection
        let startup: [[String: Any]] = [[
            "DeviceIdentifier": "disk9",
            "APFSPhysicalStores": [["DeviceIdentifier": "disk7s2"]],
            "APFSVolumes": [["MountedSnapshots": [["SnapshotMountPoint": "/"]]]],
        ]]
        check(startupPhysicalDevices(startup) == Set(["disk7"]), "external APFS startup store excluded")
        check(startupPhysicalDevices([["DeviceIdentifier": "disk8", "Partitions": [["MountPoint": "/Volumes/System"]]]]).isEmpty, "ordinary volume named System is not misclassified")

        // Access labels in EN and RU
        check(exfat.accessLabel == "Read & Write", "verified RW label (EN)")
        check(ntfs.accessLabel == "Read-Only", "verified NTFS read-only label (EN)")
        d = base
        d["MountPoint"] = ""
        check(Volume(d, whole: "disk12").accessLabel == "Not Mounted", "unmounted volume label (EN)")
        d = base
        d["MountAccessKnown"] = false
        check(Volume(d, whole: "disk12").accessLabel == "Checking Access", "unknown mount flags are not claimed as verified read-only (EN)")
        L10n.withLanguage(.ru) {
            check(exfat.accessLabel == "Чтение и запись", "verified RW label (RU)")
            check(ntfs.accessLabel == "Только чтение", "verified NTFS read-only label (RU)")
            check(Volume(d, whole: "disk12").accessLabel == "Проверка доступа", "unknown mount label (RU)")
        }

        // Structured busy CommandResult works cleanly across locales without hardcoded English prefixes
        let localizedBusy = CommandResult(code: 1, text: "Диск используется.", busy: true)
        check(busyResult(localizedBusy), "structured busy CommandResult is detected even with non-English text")
        check(!busyResult(CommandResult(code: 1, text: "I/O error", busy: true)), "fatal hardware error overrides structured busy flag")

        d = base
        d["MediaSession"] = "new-session"
        check(Volume(d, whole: "disk12").identity != exfat.identity, "replug with same BSD UUID and USB path changes attachment identity")

        let hidden: [[String: Any]] = [[
            "APFSPhysicalStores": [["DeviceIdentifier": "disk12s2"]],
            "APFSVolumes": [["DeviceIdentifier": "disk15s3", "Roles": ["Preboot"]]],
        ]]
        let mounts: [MountedFilesystem] = [
            MountedFilesystem(path: "/Volumes/EFI", source: "/dev/disk12s1", kind: "msdos", writable: true),
            MountedFilesystem(path: "/Volumes/Hidden", source: "/dev/disk15s3", kind: "apfs", writable: true),
            MountedFilesystem(path: "/Volumes/Other", source: "/dev/disk120s1", kind: "exfat", writable: true),
        ]
        check(physicalMountPaths("disk12", trees: hidden, records: mounts) == ["/Volumes/EFI", "/Volumes/Hidden"], "eject verification includes hidden EFI and synthesized APFS volumes without matching disk120")
        check(physicalDiskProtocol("USB") && !physicalDiskProtocol("Virtual Interface") && !physicalDiskProtocol("Disk Image") && !physicalDiskProtocol(""), "physical transport allowlist excludes virtual interfaces and unknown protocols")

        // Cached registry inventory + diskDescription(mounted:) signature
        check(diskDescription("invalid", mounted: []) == nil, "diskDescription accepts pre-fetched mounted snapshot parameter")
        let registry: [RegistryMedium] = [
            RegistryMedium(id: "disk12", whole: true, content: "FDisk_partition_scheme"),
            RegistryMedium(id: "disk12s1", whole: false, content: "Windows_NTFS"),
        ]
        var descriptions: [String: [String: Any]] = [
            "disk12": ["DeviceIdentifier": "disk12", "Internal": false, "VirtualOrPhysical": "Physical"],
            "disk12s1": base,
        ]
        var quick = registryInventory(media: registry, describe: { descriptions[$0] }, records: [])
        check(!quick.partial && quick.inventory.volumes.count == 1 && quick.inventory.wholes == ["disk12"], "cached physical registry discovers external MBR without StorageKit")

        do {
            var table = descriptions
            table["disk12s2"] = ["DeviceIdentifier": "disk12s2", "Internal": false, "FilesystemType": "ntfs"]
            table["disk12s3"] = ["DeviceIdentifier": "disk12s3", "Internal": false, "FilesystemType": "ntfs"]
            for (scheme, label, hiddenContent) in [
                ("GUID_partition_scheme", "GPT", "de94bba4-06d1-4d40-a16a-bfd50179d6ac"),
                ("FDisk_partition_scheme", "MBR", "Windows_Recovery"),
                ("Apple_partition_scheme", "APM", "Apple_partition_map")
            ] {
                let layout = [
                    RegistryMedium(id: "disk12", whole: true, content: scheme),
                    registry[1],
                    RegistryMedium(id: "disk12s2", whole: false, content: "Microsoft Basic Data"),
                    RegistryMedium(id: "disk12s3", whole: false, content: hiddenContent)
                ]
                let result = registryInventory(media: layout, describe: { table[$0] }, records: [])
                let visible = result.inventory.volumes
                check(!result.partial && visible.map(\.id) == ["disk12s1", "disk12s2"]
                    && visible[0].schemeLabel == label && !visible[0].ntfs && visible[1].ntfs,
                    "\(label) preserves mixed filesystems and excludes metadata partitions")
            }
            let raw = [RegistryMedium(id: "disk12", whole: true, content: "Windows_NTFS")]
            table["disk12"]?["FilesystemType"] = "ntfs"
            let wholeFS = registryInventory(media: raw, describe: { table[$0] }, records: [])
            check(wholeFS.inventory.volumes.first?.ntfs == true && wholeFS.inventory.volumes.first?.id == "disk12",
                  "NTFS filesystem directly on whole external media")
            for duplicate in registry {
                let collision = registryInventory(media: registry + [duplicate], describe: { table[$0] }, records: [])
                check(collision.partial && collision.inventory.volumes.isEmpty, "duplicate BSD name postpones ambiguous attachment")
            }
            table["disk12s1"]?["DeviceIdentifier"] = "disk12s9"
            let mismatch = registryInventory(media: registry, describe: { table[$0] }, records: [])
            check(mismatch.partial && mismatch.inventory.volumes.isEmpty, "discovery rejects mismatched partition metadata")
        }

        descriptions["disk12"]?["Internal"] = true
        check(registryInventory(media: registry, describe: { descriptions[$0] }, records: []).inventory.wholes.isEmpty, "registry excludes internal disks")
        descriptions["disk12"]?["Internal"] = false
        descriptions["disk12"]?["VirtualOrPhysical"] = "Virtual"
        check(registryInventory(media: registry, describe: { descriptions[$0] }, records: []).inventory.wholes.isEmpty, "registry excludes disk images from production inventory")
        descriptions["disk12"]?["VirtualOrPhysical"] = "Physical"

        quick = registryInventory(media: registry + [RegistryMedium(id: "disk12s2", whole: false, content: "7C3457EF-0000-11AA-AA11-00306543ECAC")], describe: { descriptions[$0] }, records: [])
        check(quick.partial && quick.inventory.wholes.isEmpty, "APFS sibling excludes entire physical disk until full topology is available")

        quick = registryInventory(media: registry, describe: { descriptions[$0] }, records: [MountedFilesystem(path: "/", source: "/dev/disk12s1", kind: "hfs", writable: false)])
        check(quick.inventory.wholes.isEmpty, "registry protects an external startup filesystem")

        descriptions.removeValue(forKey: "disk12s1")
        quick = registryInventory(media: registry, describe: { descriptions[$0] }, records: [])
        check(quick.partial && quick.inventory.wholes.isEmpty, "missing partition metadata postpones the whole disk")

        check(unmountWithArbitration("/dev/disk12", timeout: 0.1).code != 0, "native unmount rejects an invalid device before contacting macOS")

        // Capacity helpers & unpartitioned/EFI-only external disk placeholder
        var capDict = base
        capDict["TotalCapacity"] = NSNumber(value: Int64(1_000_000_000))
        capDict["AvailableSpace"] = NSNumber(value: Int64(250_000_000))
        capDict["PartitionScheme"] = "GUID_partition_scheme"
        capDict["WholeMediaName"] = "XS1000"
        let capVol = Volume(capDict, whole: "disk12")
        check(capVol.usedSpace == 750_000_000 && capVol.schemeLabel == "GPT" && capVol.mediaName == "XS1000", "volume reports capacity, GPT scheme and media name")
        check(abs((capVol.usageFraction ?? 0) - 0.75) < 0.001, "usage fraction computed accurately")

        let efiOnly: [RegistryMedium] = [
            RegistryMedium(id: "disk12", whole: true, content: "GUID_partition_scheme"),
            RegistryMedium(id: "disk12s1", whole: false, content: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"),
        ]
        let efiDesc: [String: [String: Any]] = [
            "disk12": ["DeviceIdentifier": "disk12", "MediaName": "BlankSSD", "TotalSize": NSNumber(value: Int64(1_000_000_000)), "Internal": false, "VirtualOrPhysical": "Physical"],
            "disk12s1": ["DeviceIdentifier": "disk12s1", "Internal": false],
        ]
        let efiInv = registryInventory(media: efiOnly, describe: { efiDesc[$0] }, records: []).inventory
        check(efiInv.volumes.count == 1 && efiInv.volumes[0].unpartitionedPlaceholder && !efiInv.volumes[0].supported && efiInv.volumes[0].whole == "disk12", "EFI-only external disk surfaces safe unpartitioned placeholder")

        let cyrillicBytes = Data("Проверка диска MOUNTBRIDGE_FORMAT_OK part=disk7s2".utf8)
        let midSlice = Data(cyrillicBytes.dropFirst(1))
        check(decodeUTF8Tail(midSlice).contains("MOUNTBRIDGE_FORMAT_OK part=disk7s2"), "UTF-8 mid-character slice never empties output")

        // P0-1: bsdDeviceFromMountSource for /dev/ and macOS 14/15/26 LiveFS/FSKit mount sources
        check(bsdDeviceFromMountSource("/dev/disk12") == "disk12", "bsdDeviceFromMountSource parses /dev/ whole disk")
        check(bsdDeviceFromMountSource("/dev/disk12s1") == "disk12s1", "bsdDeviceFromMountSource parses /dev/ partition")
        check(bsdDeviceFromMountSource("/dev/disk3s1s1") == "disk3s1s1", "bsdDeviceFromMountSource parses /dev/ APFS snapshot")
        check(bsdDeviceFromMountSource("exfat://disk12s1") == "disk12s1", "bsdDeviceFromMountSource parses bare exfat:// URI")
        check(bsdDeviceFromMountSource("exfat://disk12s1/MY_DRIVE") == "disk12s1", "bsdDeviceFromMountSource parses exfat:// URI with volume name")
        check(bsdDeviceFromMountSource("fat://disk4s1/USB") == "disk4s1", "bsdDeviceFromMountSource parses fat:// URI")
        check(bsdDeviceFromMountSource("msdos://disk4s1/") == "disk4s1", "bsdDeviceFromMountSource parses msdos:// URI")
        check(bsdDeviceFromMountSource("ntfs://disk5s2/Windows") == "disk5s2", "bsdDeviceFromMountSource parses ntfs:// URI")
        check(bsdDeviceFromMountSource("fskit://disk5s2/Archive") == "disk5s2", "bsdDeviceFromMountSource parses fskit:// URI")
        for badSource in [
            "",
            "disk12s1",
            "/dev/rdisk12s1",
            "/dev/disk12s1/extra",
            "127.0.0.1:/MountBridge-ABCD",
            "smb://disk12s1/share",
            "exfat://disk12s1evil/vol",
            "exfat://../disk4",
            "exfat://disk12s1\n",
            "EXFAT://disk12s1",
        ] {
            check(bsdDeviceFromMountSource(badSource) == nil, "bsdDeviceFromMountSource rejects invalid source: \(String(reflecting: badSource))")
        }

        let liveFSMounts: [MountedFilesystem] = [
            MountedFilesystem(path: "/Volumes/LiveExFAT", source: "exfat://disk12s1/LiveExFAT", kind: "exfat", writable: true),
            MountedFilesystem(path: "/Volumes/LiveFAT", source: "fat://disk12s2/LiveFAT", kind: "msdos", writable: true),
            MountedFilesystem(path: "/Volumes/OtherLive", source: "exfat://disk120s1/Other", kind: "exfat", writable: true),
        ]
        check(
            physicalMountPaths("disk12", trees: [], records: liveFSMounts) == ["/Volumes/LiveExFAT", "/Volumes/LiveFAT"],
            "physicalMountPaths matches LiveFS exfat:// and fat:// sources without matching disk120"
        )

        // P0-5: APFS lock state parsed strictly from diskutil apfs list -plist (no false-positive on unlocked unmounted volume)
        let apfsPlist: [String: Any] = [
            "Containers": [
                [
                    "Volumes": [
                        ["DeviceIdentifier": "disk15s1", "Locked": true],
                        ["DeviceIdentifier": "disk15s2", "Locked": false],
                    ]
                ]
            ]
        ]
        let lockStates = apfsLockedStates(from: apfsPlist)
        check(lockStates["disk15s1"] == true && lockStates["disk15s2"] == false, "apfsLockedStates parses true and false lock states from apfs list plist")

        // H7: runData(readTail: true) preserves output tail past maxBytes while readTail: false keeps head
        let bigOutputCmd = "/usr/bin/python3 -c 'import sys; sys.stdout.write(\"HEAD_MARKER\\n\" + \"A\" * 150000 + \"\\nTAIL_MARKER_END\\n\")'"
        let headData = runData("/bin/sh", ["-c", bigOutputCmd], timeout: 10, maxBytes: 4096, readTail: false)
        let headText = String(decoding: headData.data, as: UTF8.self)
        check(headData.code == 0 && headText.contains("HEAD_MARKER") && !headText.contains("TAIL_MARKER_END"), "runData(readTail: false) reads head for plist compatibility")

        let tailData = runData("/bin/sh", ["-c", bigOutputCmd], timeout: 10, maxBytes: 4096, readTail: true)
        let tailText = decodeUTF8Tail(tailData.data)
        check(tailData.code == 0 && tailText.contains("TAIL_MARKER_END") && !tailText.contains("HEAD_MARKER"), "runData(readTail: true) seeks to end and retains final maxBytes")

        let runTail = run("/bin/sh", ["-c", bigOutputCmd], timeout: 10)
        check(runTail.code == 0 && runTail.text.contains("TAIL_MARKER_END"), "run() retains final output tail beyond 128 KB")

        print("\(n) tests passed")
    }
}
