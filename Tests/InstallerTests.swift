// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

@main struct InstallerTests {
    static func main() throws {
        let path = "/Volumes/MountBridge-example"
        let local = "</private/var/run/mbnfs.abc123abc123/nfs>:/MountBridge-example"
        precondition(setupOwnsMount(path: path, kind: "nfs", source: local))
        let finder = "</private/var/run/mbnfs.Abc123ABC123/nfs>:/MountBridge-example/"
        precondition(setupOwnsMount(path: path, kind: "nfs", source: finder + "Моя музыка"))
        precondition(setupOwnsMount(path: path, kind: "nfs", source: finder + String(repeating: "💾", count: 24)))
        for label in ["", ".", "..", " x", "x ", "a/b", "a\\b", "<", ">", ":", "\n", "\u{7f}", String(repeating: "é", count: 49)] {
            precondition(!setupOwnsMount(path: path, kind: "nfs", source: finder + label))
        }
        for bad in ["remote:/MountBridge-example/", "127.0.0.1:/MountBridge-example/",
                    finder.replacingOccurrences(of: "/private/var/run/", with: "/private/tmp/"),
                    finder.replacingOccurrences(of: "mbnfs.", with: "test-mbnfs."),
                    finder.replacingOccurrences(of: "Abc", with: "a-b"),
                    finder.replacingOccurrences(of: "Abc", with: "01"),
                    finder.replacingOccurrences(of: "example", with: "other")] {
            precondition(!setupOwnsMount(path: path, kind: "nfs", source: bad + "MUSIC"))
        }
        precondition(setupOwnsMount(path: path, kind: "nfs", source: "127.0.0.1:/MountBridge-example"))
        precondition(setupOwnsMount(path: path, kind: "macfuse", source: "ntfs-3g"))
        precondition(!setupOwnsMount(path: path, kind: "nfs", source: "remote:/MountBridge-example"))
        precondition(!setupOwnsMount(path: path, kind: "nfs", source: "127.0.0.1:/DiskPilot-example"))
        precondition(!setupOwnsMount(path: "/Volumes/DiskPilot-example", kind: "nfs", source: "127.0.0.1:/DiskPilot-example"))
        precondition(!setupOwnsMount(path: path, kind: "hfs", source: "/dev/disk17s1"))
        precondition(!setupOwnsMount(path: path, kind: "apfs", source: "/dev/disk17s1"))
        print("PASS: setup distinguishes local NTFS mounts from unrelated images, exports and remote servers")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try checkGuardLocks(directory: root)
        precondition(mkdir(root, 0o700) == 0)
        defer { try? FileManager.default.removeItem(atPath: root) }
        for name in ["guard.lock", "dev-disk42s1.lock", "dev-disk11.lock", "operations.lock"] {
            let fd = open(root + "/" + name, O_RDWR | O_CREAT | O_EXCL, 0o600)
            let mode = name == "operations.lock" ? LOCK_SH : LOCK_EX
            precondition(fd >= 0 && flock(fd, mode | LOCK_NB) == 0)
            do {
                try checkGuardLocks(directory: root)
                fatalError("Setup accepted a guard with pending writes.")
            } catch is SetupFailure {}
            close(fd)
            try checkGuardLocks(directory: root)
        }
        precondition(symlink("guard.lock", root + "/dev-disk43.lock") == 0)
        do {
            try checkGuardLocks(directory: root)
            fatalError("Setup followed a lock symlink.")
        } catch is SetupFailure {}
        print("PASS: setup blocks active drains and unsafe locks, permits released locks")
    }
}
