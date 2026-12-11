// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct MaintenanceImageTests {
    static func main() throws {
        guard CommandLine.arguments.count >= 6 else {
            fatalError("Usage: MaintenanceImageTests <mode> <whole> <volume> <image> <reports> [expected-kind]")
        }
        let mode = CommandLine.arguments[1]
        let whole = CommandLine.arguments[2]
        let id = CommandLine.arguments[3]
        let image = CommandLine.arguments[4]
        let reports = CommandLine.arguments[5]
        guard validDevice(whole),
              validDevice(id),
              image.contains("mountbridge-maintenance-test-"),
              image.hasSuffix(".dmg") else {
            fatalError("Only own disposable image is allowed")
        }

        func validate() -> Volume? {
            let r = run("/usr/bin/hdiutil", ["info", "-plist"])
            guard r.code == 0,
                  let data = r.text.data(using: .utf8),
                  let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let images = list["images"] as? [[String: Any]],
                  images.contains(where: { info in
                      info["image-path"] as? String == image
                          && (info["system-entities"] as? [[String: Any]] ?? []).contains {
                              $0["dev-entry"] as? String == "/dev/" + whole
                          }
                  }),
                  let info = plist(["info", "-plist", whole]),
                  info["BusProtocol"] as? String == "Disk Image",
                  let description = diskDescription(id) else {
                return nil
            }
            var volume = Volume(description, whole: whole)
            volume.internalDisk = false
            return volume
        }

        guard let volume = validate() else {
            fatalError("Disposable test volume unavailable: \(id)")
        }
        let environment = MaintenanceEnvironment(
            validate: { original in
                guard let now = validate(), now.identity == original.identity else { return nil }
                return now
            },
            info: { _ in plist(["info", "-plist", whole]) },
            makeLog: {
                URL(fileURLWithPath: reports)
                    .appendingPathComponent($0 + "-" + UUID().uuidString + ".log")
            }
        )

        switch mode {
        case "hfs-verify-repair":
            precondition(volume.fs == "hfs", "Expected HFS+ volume, got \(volume.fs)")
            let verified = maintainVolume(volume, repair: false, environment: environment) { _ in }
            precondition(verified.kind == .verified, "HFS+ verify failed: \(verified.detail)")
            let approval = HealthReport(
                identity: volume.identity,
                kind: .needsRepair,
                title: "Test-only approval",
                detail: "Disposable image",
                recommendation: ""
            )
            let repaired = maintainVolume(volume, repair: true, approval: approval, acknowledged: true, environment: environment) { _ in }
            precondition(repaired.kind == .repaired, "HFS+ repair failed: \(repaired.detail)")
            print("PASS: HFS+ real verify, approved repair & post-repair reverify")

        case "clean-verify":
            let verified = maintainVolume(volume, repair: false, environment: environment) { _ in }
            precondition(verified.kind == .verified, "\(volume.fs) clean verify failed (\(verified.kind)): \(verified.detail)")
            print("PASS: \(volume.fs.uppercased()) clean verify passed")

        case "busy-verify":
            let blocked = maintainVolume(volume, repair: false, environment: environment) { _ in }
            precondition(blocked.kind == .blocked && !blocked.repairAllowed, "Busy verify must return .blocked, got \(blocked.kind): \(blocked.detail)")
            print("PASS: \(volume.fs.uppercased()) busy volume safely classified as .blocked (no repair offered)")

        case "corrupt-verify-repair":
            let damaged = maintainVolume(volume, repair: false, environment: environment) { _ in }
            precondition(damaged.kind == .needsRepair && damaged.repairAllowed, "Corrupt \(volume.fs) verify must return .needsRepair, got \(damaged.kind): \(damaged.detail)")
            let repaired = maintainVolume(volume, repair: true, approval: damaged, acknowledged: true, environment: environment) { _ in }
            precondition(repaired.kind == .repaired && repaired.logPath != nil && repaired.repairLogPath != nil, "Corrupt \(volume.fs) approved repair must return .repaired, got \(repaired.kind): \(repaired.detail)")
            print("PASS: \(volume.fs.uppercased()) real corruption detected (.needsRepair) -> approved repair -> post-repair verify (.repaired)")

        case "rescue-file":
            precondition(volume.mounted, "Volume must be mounted for rescue test")
            let srcFile = URL(fileURLWithPath: volume.mount).appendingPathComponent("payload.bin")
            let destDir = URL(fileURLWithPath: reports).appendingPathComponent("rescue-dest-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let rescueEnv = RescueEnvironment(
                validate: { original in
                    guard let now = validate(), now.identity == original.identity else { return nil }
                    return now
                },
                destinationAllowed: { dest, _ in dest.path.hasPrefix(reports) }
            )
            let saved = rescueFiles([srcFile], from: volume, to: destDir, cancellation: EjectCancellation(), environment: rescueEnv) { _ in }
            precondition(saved.completed == 1 && saved.failed == 0 && !saved.cancelled, "Rescue failed: \(saved.message)")
            let copied = saved.folder!.appendingPathComponent("001/payload.bin")
            let origData = try Data(contentsOf: srcFile)
            let rescuedData = try Data(contentsOf: copied)
            precondition(origData == rescuedData && !origData.isEmpty, "Rescued payload mismatch")
            precondition(FileManager.default.fileExists(atPath: saved.folder!.appendingPathComponent("REPORT.txt").path), "Missing REPORT.txt")
            print("PASS: \(volume.fs.uppercased()) cross-disk ditto file rescue byte-identical with REPORT.txt")

        default:
            fatalError("Unknown mode: \(mode)")
        }
    }
}
