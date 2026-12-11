// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// One failed backend attempt per environment. Reboot, macOS or driver changes
/// reopen the circuit automatically; ordinary disk errors do not trip it.
final class NTFSBackendCircuit {
    struct Failure: Codable {
        var environment: String
        var detail: String
    }

    private let lock = NSLock()
    private var failure: Failure?
    private let file: URL?
    private let environment: () -> String

    init(file: URL? = nil, environment: @escaping () -> String) {
        self.file = file
        self.environment = environment
        if let file, let data = try? Data(contentsOf: file) {
            self.failure = try? JSONDecoder().decode(Failure.self, from: data)
        }
    }

    var unavailable: String? {
        lock.lock()
        let currentFailure = failure
        lock.unlock()
        guard let currentFailure, currentFailure.environment == environment() else {
            return nil
        }
        return L(
            "ntfs.backend.unavailable",
            "NTFS write access is temporarily unavailable: macOS could not start the NTFS write driver. Built-in read-only access is used when available. Retries are paused until macOS or the driver is updated or you restart your Mac."
        )
    }

    func record(_ detail: String) {
        let recorded = Failure(environment: environment(), detail: String(detail.suffix(2000)))
        lock.lock()
        failure = recorded
        lock.unlock()
        if let file, let data = try? JSONEncoder().encode(recorded) {
            _ = writeAtomically(data: data, to: file.path, mode: 0o644)
        }
    }
}

func ntfsBackendEnvironment() -> String {
    let fm = FileManager.default
    let fusetPath = discoverFuseTServer() ?? "/Library/Application Support/fuse-t/bin/go-nfsv4"
    let fusetModified = (try? fm.attributesOfItem(atPath: fusetPath)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    let fskitEmbedded = fskitExtensionEmbedded() ? 1 : 0
    // /var/run is cleared at boot; the boot timestamp also guards persisted test/install state.
    var boot = timeval()
    var size = MemoryLayout<timeval>.size
    _ = sysctlbyname("kern.boottime", &boot, &size, nil, 0)
    return "\(boot.tv_sec)|\(ProcessInfo.processInfo.operatingSystemVersionString)|\(fusetModified)|\(fskitEmbedded)"
}

let ntfsBackendCircuit = NTFSBackendCircuit(
    file: URL(fileURLWithPath: "/var/run/local.mountbridge/backend-failure.json"),
    environment: ntfsBackendEnvironment
)

func ntfsBackendFailure(_ text: String) -> Bool {
    let lower = text.lowercased()
    return [
        "mount(8) returned 69",
        "extensionkit",
        "4099",
        "not enabled",
        "file system extension",
        "library not loaded",
    ].contains(where: lower.contains)
}
