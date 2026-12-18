// SPDX-License-Identifier: GPL-3.0-or-later
// Small native utility shared by the privileged installer and formatter.
// No script interpreter, developer tools, or user-provided code at runtime.
import CryptoKit
import Darwin
import Foundation
import Security

struct SetupFailure: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

private let helper = "MountBridge NTFS.app"
private let wrapper = "bin/ntfs-3g-nfs"
private let helperBinary = helper + "/Contents/MacOS/MountBridgeHelper"
private let required: Set<String> = [
    "MountBridgeHelper", helperBinary, helper + "/Contents/Info.plist",
    helper + "/Contents/_CodeSignature/CodeResources", "bin/ntfs-preflight", "bin/ntfs-replay",
    "bin/ntfs-undo", "bin/mkntfs", "bin/mb-guard", "bin/mb-foreground", wrapper, "lib/libmbcache.dylib"
]
private let allowed = required.union([
    "bin/mb-nfs", "bin/ntfs-3g-nfs.bin", "bin/go-nfsv4", "lib/libfuse-t-1.2.7.dylib",
    helper + "/Contents/Resources/MountBridge.icns"
])
private let locale = #"^MountBridge NTFS\.app/Contents/Resources/[A-Za-z0-9_-]+\.lproj(/Localizable\.strings)?\z"#

private func permitted(_ path: String, directory: Bool) -> Bool {
    if path.range(of: locale, options: .regularExpression) != nil {
        return directory == path.hasSuffix(".lproj")
    }
    return directory ? allowed.contains(where: { $0.hasPrefix(path + "/") }) : allowed.contains(path)
}

private func digest(_ path: String) throws -> Data {
    Data(SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)))
}

// Snapshot the entire application inside the private stage. Checking only selected
// files would require a hand-written parser for every Mach-O CodeDirectory slice.
// Here Security.framework checks the full resource seal for every architecture.
private struct Snapshot {
    private(set) var payloadFiles = Set<String>()
    private var remainingBytes = 512 * 1024 * 1024
    private var remainingNodes = 4096

    init() {}

    mutating func copy(_ source: Int32, to destination: String, relative: String = "", depth: Int = 0) throws {
        guard depth < 16, let stream = fdopendir(dup(source)) else {
            throw SetupFailure("Cannot read app directory: \(relative)")
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw SetupFailure("Failed to enumerate app contents.") }
                return
            }
            let count = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { Array($0.prefix(count)) }
            guard let name = String(bytes: bytes, encoding: .utf8), !name.isEmpty, !name.contains("/"),
                  !bytes.contains(0) else { throw SetupFailure("Invalid filename in app bundle.") }
            if name == "." || name == ".." { continue }
            remainingNodes -= 1
            let rel = relative.isEmpty ? name : relative + "/" + name
            let target = destination + "/" + name
            var info = stat()
            guard remainingNodes >= 0, fstatat(source, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  [S_IFDIR, S_IFREG].contains(info.st_mode & S_IFMT) else {
                throw SetupFailure("Unexpected file, link, or special entry: \(rel)")
            }
            let directory = (info.st_mode & S_IFMT) == S_IFDIR
            let prefix = "Resources/NTFSPayload/"
            if rel.hasPrefix(prefix) {
                let path = String(rel.dropFirst(prefix.count))
                guard permitted(path, directory: directory) else { throw SetupFailure("Unexpected NTFS payload: \(path)") }
                if !directory { payloadFiles.insert(path) }
            }

            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (directory ? O_DIRECTORY : 0)
            let input = openat(source, name, flags)
            guard input >= 0 else { throw SetupFailure("Could not open \(rel)") }
            defer { close(input) }
            var opened = stat()
            guard fstat(input, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                  opened.st_mode == info.st_mode else { throw SetupFailure("App changed during setup: \(rel)") }
            if directory {
                guard mkdir(target, 0o755) == 0 else { throw SetupFailure("Could not create \(rel)") }
                try copy(input, to: target, relative: rel, depth: depth + 1)
            } else {
                guard opened.st_nlink == 1, opened.st_size >= 0, opened.st_size <= 128 * 1024 * 1024,
                      opened.st_size <= remainingBytes else { throw SetupFailure("Invalid file size or hard link: \(rel)") }
                remainingBytes -= Int(opened.st_size)
                let output = open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard output >= 0 else { throw SetupFailure("Could not create \(rel)") }
                let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
                let reader = FileHandle(fileDescriptor: input, closeOnDealloc: false)
                var left = Int(opened.st_size)
                while left > 0 {
                    guard let data = try reader.read(upToCount: min(left, 1024 * 1024)), !data.isEmpty else {
                        throw SetupFailure("Short read from \(rel)")
                    }
                    try handle.write(contentsOf: data)
                    left -= data.count
                }
                guard fchmod(output, (opened.st_mode & 0o111) != 0 ? 0o755 : 0o644) == 0 else {
                    throw SetupFailure("Could not set permissions on \(rel)")
                }
                try handle.close()
            }
        }
    }
}

private func staticCode(_ path: String) throws -> SecStaticCode {
    var code: SecStaticCode?
    let url = URL(fileURLWithPath: path)
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
        throw SetupFailure("Missing code signature: \(url.lastPathComponent)")
    }
    return code
}

private func signingInfo(_ code: SecStaticCode, dynamic: Bool = false) throws -> [String: Any] {
    let flags = kSecCSSigningInformation | (dynamic ? kSecCSDynamicInformation : 0)
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(flags)), &info) == errSecSuccess,
          let result = info as? [String: Any] else { throw SetupFailure("Unable to read signing identity.") }
    return result
}

@discardableResult private func verify(_ path: String, matching team: String? = nil, identifier: String? = nil) throws -> String? {
    let code = try staticCode(path)
    let info = try signingInfo(code)
    let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
    var requirement: SecRequirement?
    if let expected = team ?? teamID {
        guard teamID == expected, expected.range(of: #"^[A-Za-z0-9]{10}\z"#, options: .regularExpression) != nil else {
            throw SetupFailure("Mismatched Developer ID team.")
        }
        var rule = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        rule += " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(expected)\""
        if let identifier { rule += " and identifier \"\(identifier)\"" }
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              requirement != nil else { throw SetupFailure("Invalid code signing requirement.") }
    } else {
        guard let flags = info[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue != 0 else {
            throw SetupFailure("Expected Developer ID or ad-hoc signature.")
        }
    }
    let flags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode))
    guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
        throw SetupFailure("Signature or resource verification failed: \((path as NSString).lastPathComponent)")
    }
    return teamID
}

private func dictionary(_ path: String) throws -> [String: Any] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        throw SetupFailure("Invalid application metadata.")
    }
    return result
}

private func stage(resources: String, destination: String) throws {
    let suffix = ".app/Contents/Resources"
    var info = stat()
    guard resources.hasSuffix(suffix), lstat(destination, &info) == 0,
          info.st_uid == geteuid(), info.st_mode & (S_IFMT | 0o777) == (S_IFDIR | 0o700),
          try FileManager.default.contentsOfDirectory(atPath: destination).isEmpty else {
        throw SetupFailure("Expected an empty, private staging directory and signed app bundle.")
    }
    if geteuid() == 0 {
        let pattern = #"^(/Library/PrivilegedHelperTools/mountbridge-stage\.[a-zA-Z0-9]{6}|/var/run/mountbridge-fmtbin\.[a-zA-Z0-9]{6}/payload)\z"#
        guard destination.range(of: pattern, options: .regularExpression) != nil else {
            throw SetupFailure("Unexpected installer staging path.")
        }
    }
    let source = String(resources.dropLast("/Resources".count))
    let contents = open(source, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
    guard contents >= 0 else { throw SetupFailure("Cannot open application bundle.") }
    defer { close(contents) }
    let app = destination + "/.verify.app"
    let root = app + "/Contents"
    let payload = root + "/Resources/NTFSPayload"
    guard mkdir(app, 0o700) == 0, mkdir(root, 0o755) == 0 else { throw SetupFailure("Cannot create verification directory.") }
    var snapshot = Snapshot()
    try snapshot.copy(contents, to: root)
    let paths = snapshot.payloadFiles
    guard required.isSubset(of: paths), paths.contains("bin/mb-nfs") != paths.contains("bin/ntfs-3g-nfs.bin") else {
        throw SetupFailure("Missing NTFS tools or ambiguous bridge.")
    }
    let team = try verify(app)
    guard try digest(root + "/MacOS/mb-installer") == digest(CommandLine.arguments[0]) else {
        throw SetupFailure("Installer version does not match this bundle.")
    }
    let appInfo = try dictionary(root + "/Info.plist")
    let helperInfo = try dictionary(payload + "/" + helper + "/Contents/Info.plist")
    for key in ["CFBundleVersion", "CFBundleShortVersionString"] {
        guard let expected = appInfo[key] as? String, !expected.isEmpty, helperInfo[key] as? String == expected else {
            throw SetupFailure("The app and service versions do not match.")
        }
    }
    guard let files = try dictionary(root + "/_CodeSignature/CodeResources")["files2"] as? [String: Any] else {
        throw SetupFailure("Missing resource seals.")
    }
    let sealed = Set(files.keys.filter { $0.hasPrefix("Resources/NTFSPayload/") })
    guard Set(paths.map { "Resources/NTFSPayload/" + $0 }) == sealed else {
        throw SetupFailure("Payload list differs from signed resources.")
    }
    let helperTeam = try verify(payload + "/" + helper, matching: team)
    for path in paths.sorted() {
        let file = payload + "/" + path
        let seal = files["Resources/NTFSPayload/" + path]
        let hash = (seal as? Data) ?? ((seal as? [String: Any])?["hash2"] as? Data)
        guard try hash == digest(file) else { throw SetupFailure("Payload hash mismatch: \(path)") }
        if path.hasPrefix("bin/") || path == "MountBridgeHelper" || path == helperBinary {
            // The authorized installer may retain the caller's real UID.
            // Only the effective installer identity can traverse the private
            // staging directory. Still require the file's own execute bit.
            var metadata = stat()
            guard lstat(file, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFREG,
                  metadata.st_uid == geteuid(), metadata.st_mode & S_IXUSR != 0,
                  faccessat(AT_FDCWD, file, X_OK, AT_EACCESS) == 0 else {
                throw SetupFailure("Missing executable permission: \(path)")
            }
        }
        if path == "MountBridgeHelper" || path.hasPrefix("lib/") || (path.hasPrefix("bin/") && path != wrapper) {
            let exact = ["bin/ntfs-preflight", "bin/mkntfs"].contains(path) ? String(path.dropFirst(4)) : nil
            try verify(file, matching: team ?? helperTeam, identifier: exact)
        }
    }
    for name in try FileManager.default.contentsOfDirectory(atPath: payload) {
        guard rename(payload + "/" + name, destination + "/" + name) == 0 else {
            throw SetupFailure("Unable to stage verified payload.")
        }
    }
    try FileManager.default.removeItem(atPath: app)
}

// A listening socket alone is insufficient after an update. Check the peer's
// live CodeDirectory hash against the executable just installed by this launchd job.
private func health(socketPath: String, executable: String) throws {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SetupFailure("Cannot create service probe.") }
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard socketPath.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw SetupFailure("Socket path too long.") }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: socketPath.utf8) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    var token = audit_token_t()
    var size = socklen_t(MemoryLayout<audit_token_t>.size)
    guard connected == 0, getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
          size == MemoryLayout<audit_token_t>.size, token.val.1 == geteuid() else {
        throw SetupFailure("Service is not ready.")
    }
    let attributes: NSDictionary = [kSecGuestAttributeAudit: withUnsafeBytes(of: &token) { Data($0) }]
    var guest: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
          SecCodeCheckValidity(guest, [], nil) == errSecSuccess else { throw SetupFailure("Unverified service peer.") }
    let live = try signingInfo(unsafeBitCast(guest, to: SecStaticCode.self), dynamic: true)
    let installed = try signingInfo(staticCode(executable))
    guard let unique = live[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty,
          installed[kSecCodeInfoUnique as String] as? Data == unique else {
        throw SetupFailure("The active service differs from the installed version.")
    }
}

// Operate solely on the kernel's cached mount table: a stat or URL lookup on a
// vanished server can block indefinitely. A DMG label is not a service identity.
func setupOwnsMount(path: String, kind: String, source: String) -> Bool {
    guard path.hasPrefix("/Volumes/MountBridge-"), !path.dropFirst("/Volumes/".count).contains("/") else { return false }
    if ["fuse", "fusefs", "osxfuse", "macfuse"].contains(kind) || kind.hasPrefix("macfuse_") { return true }
    guard kind == "nfs" else { return false }
    let name = path.dropFirst("/Volumes/".count)
    if source == "127.0.0.1:/" + name { return true }
    // Darwin publishes the root socket and exact export basename. The new
    // Finder label, when present, is a single additional UTF-8 component.
    let prefix = "</private/var/run/mbnfs."
    guard source.hasPrefix(prefix) else { return false }
    let endpoint = source.dropFirst(prefix.count)
    let token = endpoint.prefix(12)
    guard token.count == 12, token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return false }
    let export = endpoint.dropFirst(12).utf8
    let expected = ("/nfs>:/" + name).utf8
    guard export.starts(with: expected) else { return false }
    let suffix = export.dropFirst(expected.count)
    if suffix.isEmpty { return true } // Original socket export without a label.
    guard suffix.first == 47, name.hasPrefix("MountBridge-"), name.count > "MountBridge-".count,
          path.utf8.elementsEqual(("/Volumes/" + name).utf8) else { return false }
    let label = suffix.dropFirst()
    return (1...96).contains(label.count) && label.first != 32 && label.last != 32
        && !label.elementsEqual(".".utf8) && !label.elementsEqual("..".utf8)
        && label.allSatisfy { $0 >= 32 && $0 != 127 && !"/:<>\\".utf8.contains($0) }
}

// A disappearing mount may still have pending writes. Check the guard's real
// lock, not a stale receipt or the mere presence of a persistent lock file.
func checkGuardLocks(directory: String) throws {
    var parent = stat()
    if lstat(directory, &parent) != 0, errno == ENOENT { return }
    guard parent.st_uid == geteuid(), (parent.st_mode & (S_IFMT | 0o022)) == S_IFDIR else {
        throw SetupFailure("Unable to verify the service runtime directory.")
    }
    for name in try FileManager.default.contentsOfDirectory(atPath: directory)
        where name == "operations.lock" || name == "guard.lock" || (name.hasPrefix("dev-disk") && name.hasSuffix(".lock")) {
        let fd = open(directory + "/" + name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw SetupFailure("Unable to inspect the service lock.") }
        defer { close(fd) }
        var lock = stat()
        guard fstat(fd, &lock) == 0, lock.st_uid == geteuid(), lock.st_nlink == 1,
              (lock.st_mode & (S_IFMT | 0o022)) == S_IFREG else {
            throw SetupFailure("Unsafe service lock.")
        }
        // The helper takes a shared lock for each non-status request.
        // The setup directory keeps new operations out during this probe.
        let mode = name == "operations.lock" ? LOCK_EX : LOCK_SH
        guard flock(fd, mode | LOCK_NB) == 0 else {
            throw SetupFailure("MountBridge is finishing disk operations. Wait before retrying setup.")
        }
    }
}

private func checkIdle() throws {
    var mounts: UnsafeMutablePointer<statfs>?
    let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
    defer { if let mounts { free(mounts) } }
    guard count > 0, let mounts else { throw SetupFailure("Cannot check the current mount table.") }
    func decode<T>(_ field: inout T) -> String {
        withUnsafeBytes(of: &field) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }
    for i in 0..<Int(count) {
        var item = mounts[i]
        if setupOwnsMount(path: decode(&item.f_mntonname), kind: decode(&item.f_fstypename),
                          source: decode(&item.f_mntfromname)) {
            throw SetupFailure("Please safely eject all MountBridge NTFS volumes first, then retry setup.")
        }
    }
    try checkGuardLocks(directory: "/var/run/local.mountbridge")
}

#if !INSTALLER_TEST
@main struct Installer {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            switch args.first {
            case "stage" where args.count == 3:
                try stage(resources: args[1], destination: args[2])
            case "check-idle" where args.count == 1:
                try checkIdle()
            case "health" where args.count == 3:
                try health(socketPath: args[1], executable: args[2])
            case "format-check" where args.count == 9:
                try FormatGuard(arguments: Array(args.dropFirst())).run()
            case "authorize-format" where args.count == 11:
                try FormatGuard(arguments: Array(args.dropFirst())).run()
            default:
                throw SetupFailure("Unsupported setup operation.")
            }
        } catch {
            fputs("MountBridge: \(error)\n", stderr)
            exit(1)
        }
    }
}
#endif
