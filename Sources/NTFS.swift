// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import CommonCrypto
import Security
import ServiceManagement

// Version 11 adds read-only root blocker inspection ("blockers") and sliced unmount drain polling.
let ntfsProtocolVersion = 11

enum NTFSCacheMode: String, CaseIterable, Codable, Identifiable {
    case safe
    case fast

    static let userDefaultsKey = "ntfsCacheMode"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .safe:
            return L("ntfs.cache.safe", "Safe (Strict Durability)")
        case .fast:
            return L("ntfs.cache.fast", "Fast (Write-Back Cache)")
        }
    }

    static var preferred: NTFSCacheMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
                  let mode = NTFSCacheMode(rawValue: raw) else {
                return .safe
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: userDefaultsKey)
        }
    }
}

let fskitMinimumOSVersion = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)

func isFSKitSupportedOS(
    _ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
) -> Bool {
    if version.majorVersion != fskitMinimumOSVersion.majorVersion {
        return version.majorVersion > fskitMinimumOSVersion.majorVersion
    }
    if version.minorVersion != fskitMinimumOSVersion.minorVersion {
        return version.minorVersion > fskitMinimumOSVersion.minorVersion
    }
    return version.patchVersion >= fskitMinimumOSVersion.patchVersion
}

let stagedHelperDirectory = "/var/run/local.mountbridge/staged-helper"

private let helperDirLock = NSLock()
private var activeStagedHelperDirectory: String? = nil

func currentStagedHelperDirectory() -> String? {
    helperDirLock.lock()
    defer { helperDirLock.unlock() }
    return activeStagedHelperDirectory
}

private func setActiveStagedHelperDirectory(_ path: String?) {
    helperDirLock.lock()
    activeStagedHelperDirectory = path
    helperDirLock.unlock()
}

/// Resolves the trusted root-owned helper payload directory.
/// Never returns a user-writable `.app` bundle directory.
/// Uses `/var/run/local.mountbridge/staged-helper` only when running as root (`MountBridgeHelper`),
/// signed with a Developer ID Application certificate (`teamID != nil`), and tools have been
/// staged and verified into the root-owned staging directory.
func resolveHelperDirectory(
    executablePath: String? = Bundle.main.executablePath,
    runningAsRoot: Bool = (getuid() == 0),
    teamID: String? = currentProcessTeamIdentifier(),
    stagedDirectory: String? = currentStagedHelperDirectory(),
    isTrustedFile: (String) -> Bool = isTrustedRootOwnedFile(path:)
) -> String {
    guard runningAsRoot,
          let executablePath,
          URL(fileURLWithPath: executablePath).lastPathComponent == "MountBridgeHelper" else {
        return helperDirectory
    }
    if executablePath.hasPrefix(helperDirectory + "/"),
       isTrustedFile(helperDirectory + "/bin/ntfs-preflight") {
        return helperDirectory
    }
    if teamID != nil,
       let staged = stagedDirectory,
       staged == stagedHelperDirectory,
       isTrustedFile(staged + "/bin/ntfs-preflight") {
        return staged
    }
    return helperDirectory
}

var resolvedHelperDirectory: String {
    resolveHelperDirectory()
}

/// Returns the active MountBridge NTFS helper app URL to reveal in Finder for Full Disk Access:
/// prefers the installed system copy if present, otherwise falls back to the bundled SMAppService copy.
func resolvedServiceAppURL(
    installedPath: String = ntfsHelperApplication,
    bundle: Bundle = .main,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
) -> URL {
    if fileExists(installedPath) {
        return URL(fileURLWithPath: installedPath)
    }
    if let bundled = bundle.resourceURL?
        .appendingPathComponent("NTFSPayload")
        .appendingPathComponent("MountBridge NTFS.app") {
        return bundled
    }
    return URL(fileURLWithPath: installedPath)
}

/// Verifies that `path` is a root-owned, non-group/world-writable regular executable file
/// and that every ancestor directory from `/` down to its parent is a real (non-symlink)
/// directory owned by root with `(st_mode & 0o022) == 0` (accounting strictly for macOS's
/// SIP-protected `/var -> private/var` symlink and `/private/var/run` `0775 root:daemon`).
func isTrustedRootOwnedFile(path: String) -> Bool {
    guard !path.isEmpty,
          !path.utf8.contains(0),
          path.hasPrefix("/"),
          path != "/",
          !path.hasSuffix("/"),
          !path.contains("//") else {
        return false
    }

    let normalizedPath: String
    if path.hasPrefix("/var/run/") {
        var varStat = stat()
        guard lstat("/var", &varStat) == 0, varStat.st_uid == 0 else {
            return false
        }
        if (varStat.st_mode & S_IFMT) == S_IFLNK {
            var linkBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
            let linkLen = readlink("/var", &linkBuf, linkBuf.count - 1)
            guard linkLen > 0 else { return false }
            let target = String(cString: linkBuf)
            guard target == "private/var" || target == "/private/var" else {
                return false
            }
            normalizedPath = "/private" + path
        } else if (varStat.st_mode & S_IFMT) == S_IFDIR, (varStat.st_mode & 0o022) == 0 {
            normalizedPath = path
        } else {
            return false
        }
    } else {
        normalizedPath = path
    }

    let components = normalizedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
    guard !components.isEmpty else { return false }
    for component in components {
        if component.isEmpty || component == "." || component == ".." {
            return false
        }
    }

    var fileStat = stat()
    guard lstat(normalizedPath, &fileStat) == 0,
          (fileStat.st_mode & S_IFMT) == S_IFREG,
          fileStat.st_uid == 0,
          (fileStat.st_mode & 0o022) == 0,
          (fileStat.st_mode & 0o111) != 0 else {
        return false
    }

    var rootStat = stat()
    guard lstat("/", &rootStat) == 0,
          (rootStat.st_mode & S_IFMT) == S_IFDIR,
          rootStat.st_uid == 0,
          (rootStat.st_mode & 0o022) == 0 else {
        return false
    }

    var ancestorPath = ""
    for component in components.dropLast() {
        ancestorPath += "/" + component
        var dirStat = stat()
        guard lstat(ancestorPath, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == 0 else {
            return false
        }
        let isSystemVarRun = (ancestorPath == "/private/var/run" || ancestorPath == "/var/run")
            && (dirStat.st_gid == 0 || dirStat.st_gid == 1)
        if isSystemVarRun {
            guard (dirStat.st_mode & 0o002) == 0 else { return false }
        } else {
            guard (dirStat.st_mode & 0o022) == 0 else { return false }
        }
    }
    return true
}

private func sha256Digest(of data: Data) -> Data {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { raw in
        _ = CC_SHA256(raw.baseAddress, CC_LONG(raw.count), &digest)
    }
    return Data(digest)
}

/// Extracts the SHA-256 digest of `Contents/_CodeSignature/CodeResources` from
/// special slot `-3` (`CSSLOT_RESOURCEDIR`) of a signed Mach-O `CS_CodeDirectory` blob.
func extractResourceDirectorySHA256(fromCodeDirectory data: Data) -> Data? {
    guard data.count >= 40 else { return nil }
    func readBE32(_ offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { dest in
            data.copyBytes(to: dest, from: offset..<(offset + 4))
        }
        return UInt32(bigEndian: value)
    }
    let magic = readBE32(0)
    guard magic == 0xfade0c02 else { return nil }
    let hashOffset = Int(readBE32(16))
    let nSpecialSlots = Int(readBE32(24))
    let hashSize = Int(data[36])
    let hashType = Int(data[37])
    // CSSLOT_RESOURCEDIR = 3, SHA-256 hashType = 2, hashSize = 32.
    guard nSpecialSlots >= 3,
          hashType == 2,
          hashSize == Int(CC_SHA256_DIGEST_LENGTH) else {
        return nil
    }
    let slotOffset = hashOffset - (3 * hashSize)
    guard slotOffset >= 40, slotOffset + hashSize <= data.count else {
        return nil
    }
    let digest = data.subdata(in: slotOffset..<(slotOffset + hashSize))
    guard digest.contains(where: { $0 != 0 }) else {
        return nil
    }
    return digest
}

/// Reads the sealed SHA-256 (`hash2`) digest for `relativePath` from a parsed `CodeResources` plist.
func sealedFileHash2(inCodeResourcesPlist data: Data, forRelativePath relativePath: String) -> Data? {
    guard let plistObj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let files2 = plistObj["files2"] as? [String: Any],
          let entry = files2[relativePath] else {
        return nil
    }
    if let direct = entry as? Data, direct.count == Int(CC_SHA256_DIGEST_LENGTH) {
        return direct
    }
    if let dict = entry as? [String: Any],
       let hash2 = dict["hash2"] as? Data,
       hash2.count == Int(CC_SHA256_DIGEST_LENGTH) {
        return hash2
    }
    return nil
}

private enum StagedCopyResult {
    case copied(sha256: Data)
    case missing
    case failed
}

private func copyRegularFileNoFollow(
    fromDirFD dirFD: Int32,
    name: String,
    to destinationPath: String,
    mode: mode_t,
    maxBytes: Int64 = 128 * 1024 * 1024
) -> StagedCopyResult {
    let srcFD = Darwin.openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if srcFD < 0 {
        return errno == ENOENT ? .missing : .failed
    }
    defer { close(srcFD) }

    var srcStat = stat()
    guard fstat(srcFD, &srcStat) == 0,
          (srcStat.st_mode & S_IFMT) == S_IFREG,
          srcStat.st_size > 0,
          srcStat.st_size <= maxBytes else {
        return .failed
    }

    let dstFD = Darwin.open(destinationPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard dstFD >= 0 else { return .failed }

    var ctx = CC_SHA256_CTX()
    CC_SHA256_Init(&ctx)
    var buffer = [UInt8](repeating: 0, count: 65536)
    var totalWritten: Int64 = 0
    var ioOK = true

    while true {
        let bytesRead = buffer.withUnsafeMutableBytes { raw -> ssize_t in
            Darwin.read(srcFD, raw.baseAddress, raw.count)
        }
        if bytesRead < 0 {
            if errno == EINTR { continue }
            ioOK = false
            break
        }
        if bytesRead == 0 {
            break
        }
        totalWritten += Int64(bytesRead)
        if totalWritten > maxBytes {
            ioOK = false
            break
        }
        buffer.withUnsafeBytes { raw in
            _ = CC_SHA256_Update(&ctx, raw.baseAddress, CC_LONG(bytesRead))
        }
        var written = 0
        while written < bytesRead {
            let n = buffer.withUnsafeBytes { raw -> ssize_t in
                Darwin.write(dstFD, raw.baseAddress!.advanced(by: written), bytesRead - written)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 {
                ioOK = false
                break
            }
            written += n
        }
        if !ioOK { break }
    }

    let ownerOK = ioOK && totalWritten > 0 && (fchown(dstFD, 0, 0) == 0)
    let modeOK = ownerOK && (fchmod(dstFD, mode) == 0)
    let closeOK = (close(dstFD) == 0)
    guard modeOK && closeOK else {
        _ = Darwin.unlink(destinationPath)
        return .failed
    }

    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    CC_SHA256_Final(&digest, &ctx)
    return .copied(sha256: Data(digest))
}

private func readRegularFileNoFollow(at path: String, maxBytes: Int = 8 * 1024 * 1024) -> Data? {
    let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var st = stat()
    guard fstat(fd, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_size > 0,
          st.st_size <= Int64(maxBytes) else {
        return nil
    }

    var result = Data()
    result.reserveCapacity(Int(st.st_size))
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
            Darwin.read(fd, raw.baseAddress, raw.count)
        }
        if n < 0 {
            if errno == EINTR { continue }
            return nil
        }
        if n == 0 { break }
        if result.count + n > maxBytes { return nil }
        result.append(contentsOf: buffer[0..<n])
    }
    return result.isEmpty ? nil : result
}

private func verifyStagedMachO(
    path: String,
    requireRuntime: Bool,
    teamID: String,
    expectedIdentifiers: Set<String> = [],
    requirementString: String? = nil
) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_uid == 0,
          (st.st_mode & 0o022) == 0 else {
        return false
    }

    guard let reqStr = requirementString ?? developerIDToolRequirementString(teamID: teamID) else {
        return false
    }
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(reqStr as CFString, SecCSFlags(), &requirement) == errSecSuccess,
          let requirement else {
        return false
    }

    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
          let staticCode else {
        return false
    }

    var errorCF: Unmanaged<CFError>?
    let checkFlags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate | kSecCSCheckAllArchitectures))
    let checkStatus = SecStaticCodeCheckValidityWithErrors(staticCode, checkFlags, requirement, &errorCF)
    _ = errorCF?.takeRetainedValue()
    guard checkStatus == errSecSuccess else {
        return false
    }

    var infoCF: CFDictionary?
    let infoFlags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
    guard SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF) == errSecSuccess,
          let dict = infoCF as? [String: Any] else {
        return false
    }

    let sigFlags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
    guard (sigFlags & SecCodeSignatureFlags.adhoc.rawValue) == 0 else {
        return false
    }
    if requireRuntime {
        guard (sigFlags & SecCodeSignatureFlags.runtime.rawValue) != 0 else {
            return false
        }
    }
    guard (dict[kSecCodeInfoTeamIdentifier as String] as? String) == teamID else {
        return false
    }
    if !expectedIdentifiers.isEmpty {
        guard let actualID = dict[kSecCodeInfoIdentifier as String] as? String,
              expectedIdentifiers.contains(actualID) else {
            return false
        }
    }
    if dict[kSecCodeInfoEntitlements as String] != nil,
       dict[kSecCodeInfoEntitlementsDict as String] == nil {
        return false
    }
    let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
    guard !hasWeakeningEntitlements(entitlements) else {
        return false
    }
    return true
}

private func currentProcessCDHash() -> Data? {
    var selfCode: SecCode?
    guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess,
          let selfCode else {
        return nil
    }
    var infoCF: CFDictionary?
    let infoFlags = SecCSFlags(rawValue: UInt32(kSecCSDynamicInformation | kSecCSSigningInformation))
    guard SecCodeCopySigningInformation(unsafeBitCast(selfCode, to: SecStaticCode.self), infoFlags, &infoCF) == errSecSuccess,
          let info = infoCF as? [String: Any],
          let unique = info[kSecCodeInfoUnique as String] as? Data,
          !unique.isEmpty else {
        return nil
    }
    return unique
}

private func staticCodeCDHash(at path: String) -> Data? {
    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
          let staticCode else {
        return nil
    }
    var infoCF: CFDictionary?
    let infoFlags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
    guard SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF) == errSecSuccess,
          let info = infoCF as? [String: Any],
          let unique = info[kSecCodeInfoUnique as String] as? Data,
          !unique.isEmpty else {
        return nil
    }
    return unique
}

private func openSubdirectoryNoFollow(from parentFD: Int32, pathComponents: [String]) -> Int32 {
    guard !pathComponents.isEmpty else { return -1 }
    var currentFD: Int32 = -1
    for (index, component) in pathComponents.enumerated() {
        let baseFD = (index == 0) ? parentFD : currentFD
        let nextFD = Darwin.openat(baseFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if index > 0 && currentFD >= 0 {
            close(currentFD)
        }
        guard nextFD >= 0 else { return -1 }
        currentFD = nextFD
    }
    return currentFD
}

private func loadVerifiedBundleCodeResources(
    contentsDirFD: Int32,
    tempRootPath: String,
    teamID: String,
    isHelperAppBundle: Bool
) -> Data? {
    let macosDirFD = Darwin.openat(contentsDirFD, "MacOS", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard macosDirFD >= 0 else { return nil }
    defer { close(macosDirFD) }

    let codeSigDirFD = Darwin.openat(contentsDirFD, "_CodeSignature", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard codeSigDirFD >= 0 else { return nil }
    defer { close(codeSigDirFD) }

    let verifyAppPath = tempRootPath + "/.verify-app"
    let verifyContentsPath = verifyAppPath + "/Contents"
    let verifyMacOSPath = verifyContentsPath + "/MacOS"
    let verifyCodeSigPath = verifyContentsPath + "/_CodeSignature"
    let verifySelfHelperPath = tempRootPath + "/.verify-self-helper"
    defer {
        _ = Darwin.unlink(verifySelfHelperPath)
        _ = try? FileManager.default.removeItem(atPath: verifyAppPath)
    }

    guard mkdir(verifyAppPath, 0o700) == 0, chown(verifyAppPath, 0, 0) == 0,
          mkdir(verifyContentsPath, 0o700) == 0, chown(verifyContentsPath, 0, 0) == 0,
          mkdir(verifyMacOSPath, 0o700) == 0, chown(verifyMacOSPath, 0, 0) == 0,
          mkdir(verifyCodeSigPath, 0o700) == 0, chown(verifyCodeSigPath, 0, 0) == 0 else {
        return nil
    }

    guard case .copied = copyRegularFileNoFollow(
        fromDirFD: macosDirFD,
        name: "MountBridge",
        to: verifyMacOSPath + "/MountBridge",
        mode: 0o755
    ) else {
        return nil
    }

    guard case .copied = copyRegularFileNoFollow(
        fromDirFD: contentsDirFD,
        name: "Info.plist",
        to: verifyContentsPath + "/Info.plist",
        mode: 0o644,
        maxBytes: 4 * 1024 * 1024
    ) else {
        return nil
    }

    let stagedCRPath = verifyCodeSigPath + "/CodeResources"
    guard case .copied(let stagedCRHash) = copyRegularFileNoFollow(
        fromDirFD: codeSigDirFD,
        name: "CodeResources",
        to: stagedCRPath,
        mode: 0o644,
        maxBytes: 8 * 1024 * 1024
    ) else {
        return nil
    }

    guard let appReqStr = helperPeerRequirementString(teamID: teamID) else {
        return nil
    }
    var appRequirement: SecRequirement?
    guard SecRequirementCreateWithString(appReqStr as CFString, SecCSFlags(), &appRequirement) == errSecSuccess,
          let appRequirement else {
        return nil
    }

    var appStatic: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: verifyAppPath) as CFURL, SecCSFlags(), &appStatic) == errSecSuccess,
          let appStatic else {
        return nil
    }

    var errorCF: Unmanaged<CFError>?
    let verifyFlags = SecCSFlags(rawValue: UInt32(kSecCSDoNotValidateResources | kSecCSCheckAllArchitectures | kSecCSStrictValidate))
    let checkStatus = SecStaticCodeCheckValidityWithErrors(appStatic, verifyFlags, appRequirement, &errorCF)
    _ = errorCF?.takeRetainedValue()
    guard checkStatus == errSecSuccess else {
        return nil
    }

    var infoCF: CFDictionary?
    let infoFlags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation | kSecCSInternalInformation))
    guard SecCodeCopySigningInformation(appStatic, infoFlags, &infoCF) == errSecSuccess,
          let info = infoCF as? [String: Any] else {
        return nil
    }

    let sigFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
    guard (sigFlags & SecCodeSignatureFlags.adhoc.rawValue) == 0,
          (sigFlags & SecCodeSignatureFlags.runtime.rawValue) != 0,
          (info[kSecCodeInfoTeamIdentifier as String] as? String) == teamID else {
        return nil
    }

    var allowedAppIDs: Set<String> = [
        "io.github.mountbridge.app",
        "local.mountbridge.app",
    ]
    if let derived = derivedAppBundleIdentifier(from: Bundle.main.bundleIdentifier) {
        allowedAppIDs.insert(derived)
    }
    guard let bundleID = info[kSecCodeInfoIdentifier as String] as? String,
          allowedAppIDs.contains(bundleID) else {
        return nil
    }
    if info[kSecCodeInfoEntitlements as String] != nil,
       info[kSecCodeInfoEntitlementsDict as String] == nil {
        return nil
    }
    let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
    guard !hasWeakeningEntitlements(entitlements) else {
        return nil
    }

    guard let codeDirectory = info["CodeDirectory"] as? Data,
          let expectedCRDigest = extractResourceDirectorySHA256(fromCodeDirectory: codeDirectory),
          expectedCRDigest.contains(where: { $0 != 0 }),
          let stagedCRData = readRegularFileNoFollow(at: stagedCRPath, maxBytes: 8 * 1024 * 1024),
          stagedCRHash == expectedCRDigest,
          sha256Digest(of: stagedCRData) == expectedCRDigest else {
        return nil
    }

    // Cryptographically bind verifiedCodeResources to the running MountBridgeHelper executable:
    // copy the helper executable via dir_fd chain, confirm its CDHash equals our live process CDHash,
    // and confirm its SHA-256 matches the sealed entry inside verifiedCodeResources.
    guard let runningCDHash = currentProcessCDHash() else {
        return nil
    }
    let helperSubdirs = isHelperAppBundle
        ? ["Resources", "NTFSPayload", "MountBridge NTFS.app", "Contents", "MacOS"]
        : ["Resources", "NTFSPayload"]
    let expectedSelfResourcePath = isHelperAppBundle
        ? "Resources/NTFSPayload/MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper"
        : "Resources/NTFSPayload/MountBridgeHelper"
    let helperDirFD = openSubdirectoryNoFollow(from: contentsDirFD, pathComponents: helperSubdirs)
    guard helperDirFD >= 0 else { return nil }
    defer { close(helperDirFD) }

    guard case .copied(let stagedSelfHash) = copyRegularFileNoFollow(
        fromDirFD: helperDirFD,
        name: "MountBridgeHelper",
        to: verifySelfHelperPath,
        mode: 0o600
    ) else {
        return nil
    }
    guard let stagedSelfCDHash = staticCodeCDHash(at: verifySelfHelperPath),
          stagedSelfCDHash == runningCDHash,
          let sealedSelfHash = sealedFileHash2(
            inCodeResourcesPlist: stagedCRData,
            forRelativePath: expectedSelfResourcePath
          ),
          sealedSelfHash == stagedSelfHash else {
        return nil
    }

    return stagedCRData
}

/// Atomically stages and cryptographically verifies helper payload tools into a root-owned
/// directory under `/var/run/local.mountbridge/staged-helper` when `MountBridgeHelper` runs as root
/// from a Developer ID signed `SMAppService` `.app` bundle.
/// Never executes binaries from a user-owned `.app` bundle.
@discardableResult
func stageVerifiedHelperToolsIfNeeded() -> Bool {
    guard getuid() == 0,
          let executablePath = Bundle.main.executablePath,
          URL(fileURLWithPath: executablePath).lastPathComponent == "MountBridgeHelper" else {
        setActiveStagedHelperDirectory(nil)
        return false
    }

    if executablePath.hasPrefix(helperDirectory + "/"),
       isTrustedRootOwnedFile(path: helperDirectory + "/bin/ntfs-preflight") {
        setActiveStagedHelperDirectory(nil)
        return true
    }

    guard let selfTeamID = currentProcessTeamIdentifier() else {
        setActiveStagedHelperDirectory(nil)
        return false
    }

    let runDir = "/var/run/local.mountbridge"
    var runStat = stat()
    if lstat(runDir, &runStat) != 0 {
        guard mkdir(runDir, 0o755) == 0,
              chown(runDir, 0, 0) == 0,
              chmod(runDir, 0o755) == 0,
              lstat(runDir, &runStat) == 0 else {
            setActiveStagedHelperDirectory(nil)
            return false
        }
    }
    guard (runStat.st_mode & S_IFMT) == S_IFDIR,
          runStat.st_uid == 0,
          (runStat.st_mode & 0o022) == 0 else {
        setActiveStagedHelperDirectory(nil)
        return false
    }

    let bundleURL = Bundle.main.bundleURL
    let isHelperAppBundle = (bundleURL.lastPathComponent == "MountBridge NTFS.app")
    let sourcePayloadURL: URL
    if isHelperAppBundle {
        sourcePayloadURL = bundleURL.deletingLastPathComponent()
    } else {
        sourcePayloadURL = URL(fileURLWithPath: executablePath).deletingLastPathComponent()
    }
    let enclosingContentsURL = sourcePayloadURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    guard enclosingContentsURL.lastPathComponent == "Contents" else {
        setActiveStagedHelperDirectory(nil)
        return false
    }

    // Anchor all reads at the single Contents dir_fd opened with O_DIRECTORY | O_NOFOLLOW.
    let contentsDirFD = Darwin.open(enclosingContentsURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard contentsDirFD >= 0 else {
        setActiveStagedHelperDirectory(nil)
        return false
    }
    defer { close(contentsDirFD) }

    let srcBinFD = openSubdirectoryNoFollow(from: contentsDirFD, pathComponents: ["Resources", "NTFSPayload", "bin"])
    let srcLibFD = openSubdirectoryNoFollow(from: contentsDirFD, pathComponents: ["Resources", "NTFSPayload", "lib"])
    defer {
        if srcBinFD >= 0 { close(srcBinFD) }
        if srcLibFD >= 0 { close(srcLibFD) }
    }
    guard srcBinFD >= 0, srcLibFD >= 0 else {
        setActiveStagedHelperDirectory(nil)
        return false
    }

    let tmpRoot = runDir + "/.stage-\(getpid())-\(UUID().uuidString)"
    let tmpBin = tmpRoot + "/bin"
    let tmpLib = tmpRoot + "/lib"
    guard mkdir(tmpRoot, 0o700) == 0,
          chown(tmpRoot, 0, 0) == 0,
          mkdir(tmpBin, 0o700) == 0,
          chown(tmpBin, 0, 0) == 0,
          mkdir(tmpLib, 0o700) == 0,
          chown(tmpLib, 0, 0) == 0 else {
        _ = try? FileManager.default.removeItem(atPath: tmpRoot)
        setActiveStagedHelperDirectory(nil)
        return false
    }

    var published = false
    defer {
        if !published {
            _ = chmod(tmpRoot, 0o700)
            _ = try? FileManager.default.removeItem(atPath: tmpRoot)
        }
    }

    guard let verifiedCodeResources = loadVerifiedBundleCodeResources(
        contentsDirFD: contentsDirFD,
        tempRootPath: tmpRoot,
        teamID: selfTeamID,
        isHelperAppBundle: isHelperAppBundle
    ) else {
        setActiveStagedHelperDirectory(nil)
        return false
    }

    struct PayloadSpec {
        let subdir: String
        let name: String
        let mode: mode_t
        let required: Bool
        let isMachO: Bool
        let requireRuntime: Bool
        let expectedIdentifiers: Set<String>
    }

    let specs: [PayloadSpec] = [
        PayloadSpec(subdir: "bin", name: "ntfs-preflight", mode: 0o755, required: true, isMachO: true, requireRuntime: true, expectedIdentifiers: ["ntfs-preflight"]),
        PayloadSpec(subdir: "bin", name: "ntfs-replay", mode: 0o755, required: true, isMachO: true, requireRuntime: true, expectedIdentifiers: ["ntfs-replay"]),
        PayloadSpec(subdir: "bin", name: "ntfs-undo", mode: 0o755, required: true, isMachO: true, requireRuntime: true, expectedIdentifiers: ["ntfs-undo"]),
        PayloadSpec(subdir: "bin", name: "mkntfs", mode: 0o755, required: true, isMachO: true, requireRuntime: true, expectedIdentifiers: ["mkntfs"]),
        PayloadSpec(subdir: "bin", name: "mb-foreground", mode: 0o755, required: true, isMachO: true, requireRuntime: true, expectedIdentifiers: ["mb-foreground"]),
        PayloadSpec(subdir: "bin", name: "mb-guard", mode: 0o755, required: true, isMachO: true, requireRuntime: true, expectedIdentifiers: ["mb-guard"]),
        PayloadSpec(subdir: "bin", name: "ntfs-3g-nfs", mode: 0o755, required: true, isMachO: false, requireRuntime: false, expectedIdentifiers: []),
        PayloadSpec(subdir: "lib", name: "libmbcache.dylib", mode: 0o755, required: true, isMachO: true, requireRuntime: false, expectedIdentifiers: ["libmbcache", "libmbcache.dylib"]),
        PayloadSpec(subdir: "bin", name: "mb-nfs", mode: 0o755, required: false, isMachO: true, requireRuntime: true, expectedIdentifiers: ["mb-nfs"]),
        PayloadSpec(subdir: "bin", name: "ntfs-3g-nfs.bin", mode: 0o755, required: false, isMachO: true, requireRuntime: true, expectedIdentifiers: ["ntfs-3g-nfs", "ntfs-3g-nfs.bin"]),
        PayloadSpec(subdir: "bin", name: "go-nfsv4", mode: 0o755, required: false, isMachO: true, requireRuntime: true, expectedIdentifiers: ["go-nfsv4"]),
        PayloadSpec(subdir: "lib", name: "libfuse-t-1.2.7.dylib", mode: 0o755, required: false, isMachO: true, requireRuntime: false, expectedIdentifiers: ["libfuse-t-1", "libfuse-t-1.2.7", "libfuse-t-1.2.7.dylib"]),
    ]

    for spec in specs {
        let dirFD = (spec.subdir == "bin") ? srcBinFD : srcLibFD
        let dstDir = (spec.subdir == "bin") ? tmpBin : tmpLib
        let dstPath = dstDir + "/" + spec.name
        switch copyRegularFileNoFollow(fromDirFD: dirFD, name: spec.name, to: dstPath, mode: spec.mode) {
        case .missing:
            if spec.required {
                setActiveStagedHelperDirectory(nil)
                return false
            }
        case .failed:
            setActiveStagedHelperDirectory(nil)
            return false
        case .copied(let digest):
            // Verify sealed CodeResources SHA-256 for EVERY staged file (both Mach-O tools/dylibs and scripts).
            let resourceKey = "Resources/NTFSPayload/\(spec.subdir)/\(spec.name)"
            guard let expectedHash = sealedFileHash2(
                inCodeResourcesPlist: verifiedCodeResources,
                forRelativePath: resourceKey
            ), expectedHash == digest else {
                setActiveStagedHelperDirectory(nil)
                return false
            }
            if spec.isMachO {
                guard verifyStagedMachO(
                    path: dstPath,
                    requireRuntime: spec.requireRuntime,
                    teamID: selfTeamID,
                    expectedIdentifiers: spec.expectedIdentifiers
                ) else {
                    setActiveStagedHelperDirectory(nil)
                    return false
                }
            }
        }
    }

    guard chown(tmpBin, 0, 0) == 0, chmod(tmpBin, 0o755) == 0,
          chown(tmpLib, 0, 0) == 0, chmod(tmpLib, 0o755) == 0,
          chown(tmpRoot, 0, 0) == 0, chmod(tmpRoot, 0o755) == 0 else {
        setActiveStagedHelperDirectory(nil)
        return false
    }

    var existingStat = stat()
    if lstat(stagedHelperDirectory, &existingStat) == 0 {
        if (existingStat.st_mode & S_IFMT) == S_IFDIR {
            guard Darwin.renamex_np(tmpRoot, stagedHelperDirectory, UInt32(RENAME_SWAP)) == 0 else {
                setActiveStagedHelperDirectory(nil)
                return false
            }
            published = true
            // Remove the previous staged directory now residing at tmpRoot.
            _ = chmod(tmpRoot, 0o700)
            _ = try? FileManager.default.removeItem(atPath: tmpRoot)
        } else {
            _ = Darwin.unlink(stagedHelperDirectory)
            guard Darwin.rename(tmpRoot, stagedHelperDirectory) == 0 else {
                setActiveStagedHelperDirectory(nil)
                return false
            }
            published = true
        }
    } else {
        guard Darwin.rename(tmpRoot, stagedHelperDirectory) == 0 else {
            setActiveStagedHelperDirectory(nil)
            return false
        }
        published = true
    }

    guard isTrustedRootOwnedFile(path: stagedHelperDirectory + "/bin/ntfs-preflight") else {
        setActiveStagedHelperDirectory(nil)
        return false
    }
    setActiveStagedHelperDirectory(stagedHelperDirectory)
    return true
}

func discoverFuseTServerCandidates(helperDir: String = resolvedHelperDirectory) -> [String] {
    [
        helperDir + "/bin/go-nfsv4",
        "/Library/Application Support/fuse-t/bin/go-nfsv4",
    ]
}

func discoverFuseTServer(
    in candidates: [String],
    validator: (String) -> Bool = isTrustedRootOwnedFile(path:)
) -> String? {
    candidates.first { validator($0) }
}

func discoverFuseTServer() -> String? {
    discoverFuseTServer(in: discoverFuseTServerCandidates(), validator: isTrustedRootOwnedFile(path:))
}

func fskitExtensionEmbedded(in bundle: Bundle = .main) -> Bool {
    let fm = FileManager.default
    var candidates: [String] = []
    if let plugIns = bundle.builtInPlugInsURL {
        candidates.append(plugIns.appendingPathComponent("MountBridgeNTFS.appex").path)
    }
    candidates.append(bundle.bundleURL.appendingPathComponent("Contents/Extensions/MountBridgeNTFS.appex").path)
    if bundle.bundleURL.lastPathComponent == "MountBridge NTFS.app" {
        let enclosingContents = bundle.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(enclosingContents.appendingPathComponent("Extensions/MountBridgeNTFS.appex").path)
    }
    for path in candidates {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            return true
        }
    }
    return false
}

func isLocalNTFSDriverExecutable(at path: String, runningAsRoot: Bool = (getuid() == 0)) -> Bool {
    if runningAsRoot {
        return isTrustedRootOwnedFile(path: path)
    }
    return FileManager.default.isExecutableFile(atPath: path)
}

func hasOpenNTFSBridge(helperDir: String = resolvedHelperDirectory, runningAsRoot: Bool = (getuid() == 0)) -> Bool {
    ["bin/ntfs-3g-nfs", "bin/mb-nfs", "bin/mb-guard", "lib/libmbcache.dylib"].allSatisfy {
        isLocalNTFSDriverExecutable(at: helperDir + "/" + $0, runningAsRoot: runningAsRoot)
    }
}

func hasLocalNTFSBridge(
    helperDir: String = resolvedHelperDirectory,
    fuseTServer: String? = discoverFuseTServer(),
    runningAsRoot: Bool = (getuid() == 0)
) -> Bool {
    if hasOpenNTFSBridge(helperDir: helperDir, runningAsRoot: runningAsRoot) { return true }
    guard fuseTServer != nil else { return false }
    return ["bin/ntfs-3g-nfs", "bin/ntfs-3g-nfs.bin", "bin/mb-guard",
            "lib/libfuse-t-1.2.7.dylib", "lib/libmbcache.dylib"].allSatisfy {
        isLocalNTFSDriverExecutable(at: helperDir + "/" + $0, runningAsRoot: runningAsRoot)
    }
}

func detectedNTFSBackendKind(
    in bundle: Bundle = .main,
    helperDir: String = resolvedHelperDirectory,
    fuseTServer: String? = discoverFuseTServer(),
    runningAsRoot: Bool = (getuid() == 0),
    osSupportsFSKit: Bool = isFSKitSupportedOS()
) -> String {
    if hasOpenNTFSBridge(helperDir: helperDir, runningAsRoot: runningAsRoot) { return NTFSBackendKind.localNFS }
    if let server = fuseTServer,
       hasLocalNTFSBridge(helperDir: helperDir, fuseTServer: server, runningAsRoot: runningAsRoot) {
        return server == helperDir + "/bin/go-nfsv4"
            ? NTFSBackendKind.fusetBundled
            : NTFSBackendKind.fusetSystem
    }
    if fskitExtensionEmbedded(in: bundle) && osSupportsFSKit {
        return NTFSBackendKind.fskit
    }
    return NTFSBackendKind.none
}

var ntfsUsesLocalBridge: Bool {
    hasLocalNTFSBridge()
}

enum HelperServiceStatus: String, Equatable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
}

enum HelperServiceManager {
    static func daemonService(plistName: String = daemonPlistName) -> SMAppService {
        SMAppService.daemon(plistName: plistName)
    }

    static func status(plistName: String = daemonPlistName) -> HelperServiceStatus {
        switch daemonService(plistName: plistName).status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered:
            return .notRegistered
        case .notFound:
            return .notFound
        @unknown default:
            return .notRegistered
        }
    }

    static func register(plistName: String = daemonPlistName) throws {
        try daemonService(plistName: plistName).register()
    }

    static func unregister(plistName: String = daemonPlistName) throws {
        try daemonService(plistName: plistName).unregister()
    }

    static func statusDescription(_ status: HelperServiceStatus) -> String {
        switch status {
        case .enabled:
            return L("helper.service.enabled", "Enabled")
        case .requiresApproval:
            return L("helper.service.requires_approval", "Needs approval in System Settings")
        case .notRegistered:
            return L("helper.service.not_registered", "Not installed")
        case .notFound:
            return L("helper.service.not_found", "Service definition missing")
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

struct NTFSLocalMount: Codable, Equatable {
    var device: String
    var identity: String
    var path: String
    var source: String
    var guardPID: Int32? = nil
    var guardStartSec: UInt64? = nil
    var guardStartUsec: UInt64? = nil
    var lockPath: String? = nil
    var cacheMode: String? = nil
}

func localNTFSRecord(_ record: MountedFilesystem, path: String) -> Bool {
    // String operations only: URL(fileURLWithPath:) asks the file system whether the path is a
    // folder, and on a mount whose server died that question never returns.
    guard record.kind == "nfs", record.path == path, let name = path.split(separator: "/").last else { return false }
    if record.source == "127.0.0.1:/" + name { return true }
    // Darwin publishes the root socket and exact export basename. The new
    // Finder label, when present, is a single additional UTF-8 component.
    let prefix = "</private/var/run/mbnfs."
    guard record.source.hasPrefix(prefix) else { return false }
    let endpoint = record.source.dropFirst(prefix.count)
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

func writeAtomically(data: Data, to destinationPath: String, mode: mode_t) -> Bool {
    let destURL = URL(fileURLWithPath: destinationPath)
    let dirURL = destURL.deletingLastPathComponent()
    let tmpURL = dirURL.appendingPathComponent(".\(destURL.lastPathComponent).tmp-\(getpid())-\(UUID().uuidString)")
    let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    guard fd >= 0 else { return false }

    let wroteAll = data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return data.isEmpty }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    let chmodOK = wroteAll && (fchmod(fd, mode) == 0)
    let closeOK = (close(fd) == 0)
    guard chmodOK && closeOK else {
        _ = Darwin.unlink(tmpURL.path)
        return false
    }
    if Darwin.rename(tmpURL.path, destinationPath) != 0 {
        _ = Darwin.unlink(tmpURL.path)
        return false
    }
    return true
}

func processIdentityInfo(pid: Int32) -> (uid: UInt32, startSec: UInt64, startUsec: UInt64)? {
    guard pid > 0 else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
    guard ret == size else { return nil }
    return (info.pbi_uid, info.pbi_start_tvsec, info.pbi_start_tvusec)
}

func processStartTime(pid: Int32) -> (sec: UInt64, usec: UInt64)? {
    guard let info = processIdentityInfo(pid: pid) else { return nil }
    return (info.startSec, info.startUsec)
}

func isDeviceLockHeld(at lockPath: String, requireRootOwned: Bool = true) -> Bool {
    let fd = Darwin.open(lockPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }

    var st = stat()
    guard fstat(fd, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          (!requireRootOwned || st.st_uid == 0) else {
        return false
    }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        _ = flock(fd, LOCK_UN)
        return false
    }
    return errno == EWOULDBLOCK
}

func localNTFSReceipt(_ device: String) -> NTFSLocalMount? {
    guard validDevice(device) else { return nil }
    var parent = stat()
    guard lstat("/var/run/local.mountbridge", &parent) == 0,
          parent.st_uid == 0,
          (parent.st_mode & S_IFMT) == S_IFDIR,
          (parent.st_mode & 0o022) == 0 else {
        return nil
    }
    let fd = Darwin.open("/var/run/local.mountbridge/mount-\(device).json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var st = stat()
    guard fstat(fd, &st) == 0,
          st.st_uid == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          (st.st_mode & 0o022) == 0,
          st.st_size > 0,
          st.st_size <= 8192 else {
        return nil
    }

    var bytes = [UInt8](repeating: 0, count: Int(st.st_size))
    let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
    guard n == bytes.count,
          let receipt = try? JSONDecoder().decode(NTFSLocalMount.self, from: Data(bytes)),
          receipt.device == device else {
        return nil
    }
    return receipt
}

func isValidNTFSMountPath(_ path: String, for volume: Volume) -> Bool {
    guard let token = ntfsMountToken(volume), validDevice(volume.id) else {
        return false
    }
    let primary = "/Volumes/MountBridge-" + token
    let disambiguated = primary + "-" + volume.id
    return path == primary || path == disambiguated
}

func allLocalNTFSReceipts(in directory: String = "/var/run/local.mountbridge") -> [NTFSLocalMount] {
    var parent = stat()
    guard lstat(directory, &parent) == 0,
          parent.st_uid == 0,
          (parent.st_mode & S_IFMT) == S_IFDIR,
          (parent.st_mode & 0o022) == 0,
          let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
        return []
    }
    var receipts: [NTFSLocalMount] = []
    for entry in entries where entry.hasPrefix("mount-") && entry.hasSuffix(".json") {
        let device = String(entry.dropFirst("mount-".count).dropLast(".json".count))
        guard validDevice(device) else { continue }
        if directory == "/var/run/local.mountbridge", let receipt = localNTFSReceipt(device) {
            receipts.append(receipt)
        }
    }
    return receipts
}

func registerLocalNTFS(
    _ volume: Volume,
    path: String,
    guardPID: Int32? = nil,
    cacheMode: String? = nil
) -> Bool {
    guard getuid() == 0,
          validDevice(volume.id),
          isValidNTFSMountPath(path, for: volume),
          let record = mountedFilesystems().first(where: { localNTFSRecord($0, path: path) }) else {
        return false
    }

    let start = guardPID.flatMap { processStartTime(pid: $0) }
    let receipt = NTFSLocalMount(
        device: volume.id,
        identity: volume.identity,
        path: path,
        source: record.source,
        guardPID: guardPID,
        guardStartSec: start?.sec,
        guardStartUsec: start?.usec,
        lockPath: "/var/run/local.mountbridge/dev-\(volume.id).lock",
        cacheMode: cacheMode
    )
    guard let data = try? JSONEncoder().encode(receipt) else { return false }
    let destination = "/var/run/local.mountbridge/mount-\(volume.id).json"
    return writeAtomically(data: data, to: destination, mode: 0o644)
}

/// MBR NTFS often has no UUID in Disk Arbitration. Use the IOMedia attachment
/// identity instead; it changes when a device is removed/reinserted. Never use
/// just a label or BSD name, which can be reused by an unrelated device.
var diskPilotConflictMessage: String {
    L("ntfs.legacy.conflict", "DiskPilot still has an NTFS connection for this volume. Close open files and safely eject the drive in DiskPilot. If DiskPilot is gone, save your work and restart your Mac. Then refresh the drive list.")
}

func hasDiskPilotExport(_ volume: Volume, mounted: [MountedFilesystem]) -> Bool {
    guard volume.ntfs, let token = ntfsMountToken(volume) else { return false }
    let legacy = "/Volumes/DiskPilot-" + token
    return mounted.contains { localNTFSRecord($0, path: legacy) }
}

func ntfsMountToken(_ volume: Volume) -> String? {
    if !volume.uuid.isEmpty {
        guard volume.uuid.count <= 64,
              volume.uuid.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            return nil
        }
        return volume.uuid
    }
    guard validDevice(volume.id),
          !volume.devicePath.isEmpty,
          let session = UInt64(volume.mediaSession),
          session > 0,
          String(session) == volume.mediaSession else {
        return nil
    }
    return "session-\(session)-\(volume.id)"
}

struct MountedFilesystem {
    let path: String
    let source: String
    let kind: String
    let writable: Bool
    var totalBytes: Int64 = 0
    var availableBytes: Int64 = 0
    var fsid0: Int32 = 0
    var fsid1: Int32 = 0
}

func safeByteCount(_ blocks: UInt64, _ blockSize: UInt32) -> Int64 {
    guard blockSize > 0 else { return 0 }
    let (product, overflow) = blocks.multipliedReportingOverflow(by: UInt64(blockSize))
    guard !overflow, product <= UInt64(Int64.max) else { return 0 }
    return Int64(product)
}

/// Darwin NFS_MOUNTINFO v0 (nfs/nfs.h). Both XDR bitmaps have a one-word
/// length prefix. The flags bitmap is the first optional attribute.
func decodeNFSNotResponding(_ words: [UInt32], reportedBytes: Int) -> Bool? {
    let capacity = words.count * MemoryLayout<UInt32>.size
    guard words.count >= 6, words[0] == 0 else { return nil }
    let declared = Int(UInt32(bigEndian: words[1]))
    // Darwin may set oldlen to zero even when it filled the caller's buffer.
    // In that case the embedded XDR length is still bounded by our allocation.
    guard declared >= 24, declared <= capacity, declared.isMultiple(of: 4),
          reportedBytes == 0 || (reportedBytes >= declared && reportedBytes <= capacity),
          UInt32(bigEndian: words[2]) == 1, UInt32(bigEndian: words[3]) & 1 != 0,
          UInt32(bigEndian: words[4]) == 1, words[5] != UInt32.max else { return nil }
    let flags = UInt32(bigEndian: words[5])
    return flags & 0x03 != 0 // NFS_MIFLAG_DEAD or NFS_MIFLAG_NOTRESP
}

/// Read cached kernel status by FSID like nfsstat -m. Never touch the
/// mountpoint. Call off the main thread only for the selected NFS records.
func nfsNotResponding(_ record: MountedFilesystem) -> Bool? {
    guard record.kind == "nfs", record.fsid0 != 0 || record.fsid1 != 0 else { return nil }
    var config = vfsconf()
    guard getvfsbyname("nfs", &config) == 0 else { return nil }
    var mib: [Int32] = [CTL_VFS, config.vfc_typenum, 6] // NFS_MOUNTINFO
    var words = [UInt32](repeating: 0, count: 16_384)
    words[0] = UInt32(bitPattern: record.fsid0).bigEndian
    words[1] = UInt32(bitPattern: record.fsid1).bigEndian
    words[5] = .max // detect an incomplete header even when oldlen is zero
    var length = words.count * MemoryLayout<UInt32>.size
    let result = words.withUnsafeMutableBytes { raw in
        sysctl(&mib, 3, raw.baseAddress, &length, nil, 0)
    }
    guard result == 0 else { return nil }
    return decodeNFSNotResponding(words, reportedBytes: length)
}

func mountedFilesystems() -> [MountedFilesystem] {
    var records: UnsafeMutablePointer<statfs>?
    let count = getmntinfo_r_np(&records, MNT_NOWAIT)
    defer {
        if let records { free(records) }
    }
    guard count > 0, let records else { return [] }
    return (0..<Int(count)).map { i in
        var r = records[i]
        func decode<T>(_ v: inout T) -> String {
            withUnsafeBytes(of: &v) {
                String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
        }
        let total = safeByteCount(r.f_blocks, r.f_bsize)
        let avail = safeByteCount(r.f_bavail, r.f_bsize)
        return MountedFilesystem(
            path: decode(&r.f_mntonname),
            source: decode(&r.f_mntfromname),
            kind: decode(&r.f_fstypename),
            writable: (r.f_flags & UInt32(MNT_RDONLY)) == 0,
            totalBytes: total,
            availableBytes: avail,
            fsid0: r.f_fsid.val.0,
            fsid1: r.f_fsid.val.1
        )
    }
}

func ntfsLocalMountOptions(uid: uid_t, readOnly: Bool = false) -> String {
    "backend=nfs,location=127.0.0.1,quiet,no_detach,norecover,windows_names,noatime,nodev,nosuid,uid=\(uid),gid=20"
        + (readOnly ? ",ro" : "")
}

private let helperActivityLock = NSLock()
private var activeHelperOps = 0

private func helperBusy() -> Bool {
    helperActivityLock.lock()
    defer { helperActivityLock.unlock() }
    return activeHelperOps > 0
}

func ntfsServiceStatus() -> Reply {
    if helperBusy() {
        return Reply(
            ok: false,
            message: L("ntfs.service.busy", "NTFS helper is currently performing a disk operation…"),
            uncertain: true,
            code: ReplyCode.uncertain,
            backendKind: detectedNTFSBackendKind()
        )
    }
    let reply = helperCall(Request(action: "status", device: "", identity: ""), timeout: 3)
    if reply.uncertain == true || reply.notStarted == true || reply.code == ReplyCode.permissionRequired {
        return reply
    }
    if let installed = reply.protocolVersion, installed < ntfsProtocolVersion {
        return Reply(
            ok: false,
            message: L(
                "ntfs.service.update_required",
                "An older version of the NTFS service is installed (v%d required). Update the NTFS service to continue.",
                ntfsProtocolVersion
            ),
            protocolVersion: installed,
            code: ReplyCode.unsupported,
            backendKind: reply.backendKind ?? detectedNTFSBackendKind()
        )
    }
    guard reply.protocolVersion == ntfsProtocolVersion else {
        return Reply(
            ok: false,
            message: L("ntfs.service.setup_required", "NTFS: write service setup required"),
            protocolVersion: reply.protocolVersion,
            code: ReplyCode.notStarted,
            backendKind: reply.backendKind ?? detectedNTFSBackendKind()
        )
    }
    return reply
}

func pruneNTFSUndoJournals() -> Reply {
    helperCall(Request(action: "pruneUndo", device: "", identity: ""), timeout: 30)
}

let helperDirectory = "/Library/PrivilegedHelperTools/local.mountbridge"
let ntfsHelperApplication = helperDirectory + "/MountBridge NTFS.app"
let socketPath = "/var/run/local.mountbridge/control.sock"

struct Request: Codable {
    var action: String
    var device: String
    var identity: String
    var cacheMode: String? = nil
    var formatLabel: String? = nil
    var formatScheme: String? = nil
    var formatSize: Int64? = nil
    var formatMediaName: String? = nil
    var formatSession: String? = nil
    var formatAuthToken: String? = nil
    var language: String? = nil
    var unmountTimeout: Int? = nil
}

struct FormatAuthorizationTicket: Codable, Equatable {
    var token: String
    var uid: UInt32
    var whole: String
    var label: String
    var scheme: String
    var size: Int64
    var mediaName: String
    var mediaSession: String
    var issuedAt: Int64
    var expiresAt: Int64
}

func isValidFormatAuthToken(_ token: String) -> Bool {
    guard token.count == 64 else { return false }
    return token.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
}

/// Validates and atomically consumes a single-use root-owned format authorization ticket
/// created by `mb-installer authorize-format` under administrator authorization.
func consumeFormatAuthorizationTicket(
    token: String,
    request: Request,
    peerUID: uid_t,
    authDirectory: String = "/var/run/local.mountbridge/format-auth",
    expectedOwner: uid_t = 0,
    now: Int64 = Int64(Date().timeIntervalSince1970)
) -> Bool {
    guard isValidFormatAuthToken(token),
          validWholeDisk(request.device),
          let label = request.formatLabel,
          let scheme = request.formatScheme,
          let size = request.formatSize,
          size > 0,
          let session = request.formatSession,
          !session.isEmpty else {
        return false
    }

    let parentDir = (authDirectory as NSString).deletingLastPathComponent
    var parentStat = stat()
    guard lstat(parentDir, &parentStat) == 0,
          (parentStat.st_mode & S_IFMT) == S_IFDIR,
          parentStat.st_uid == expectedOwner,
          (parentStat.st_mode & 0o022) == 0 else {
        return false
    }

    let dirFD = Darwin.open(authDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard dirFD >= 0 else { return false }
    defer { close(dirFD) }

    var dirStat = stat()
    guard fstat(dirFD, &dirStat) == 0,
          (dirStat.st_mode & S_IFMT) == S_IFDIR,
          dirStat.st_uid == expectedOwner,
          (dirStat.st_mode & 0o077) == 0 else {
        return false
    }

    let filename = "token-\(token).json"
    let fd = Darwin.openat(dirFD, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }

    var fileStat = stat()
    guard fstat(fd, &fileStat) == 0,
          (fileStat.st_mode & S_IFMT) == S_IFREG,
          fileStat.st_uid == expectedOwner,
          (fileStat.st_mode & 0o077) == 0,
          fileStat.st_nlink == 1,
          fileStat.st_size > 0,
          fileStat.st_size <= 4096 else {
        _ = Darwin.unlinkat(dirFD, filename, 0)
        return false
    }

    // Consume immediately before parsing/validating so a ticket can never be replayed.
    guard Darwin.unlinkat(dirFD, filename, 0) == 0 else {
        return false
    }

    var bytes = [UInt8](repeating: 0, count: Int(fileStat.st_size))
    let readCount = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
    guard readCount == bytes.count,
          let ticket = try? JSONDecoder().decode(FormatAuthorizationTicket.self, from: Data(bytes)) else {
        return false
    }

    let expectedMediaName = request.formatMediaName ?? ""
    guard ticket.token == token,
          ticket.uid == UInt32(peerUID),
          ticket.whole == request.device,
          ticket.label == label,
          ticket.scheme == scheme,
          ticket.size == size,
          ticket.mediaName == expectedMediaName,
          ticket.mediaSession == session,
          ticket.expiresAt >= ticket.issuedAt,
          ticket.expiresAt - ticket.issuedAt <= 120,
          now >= ticket.issuedAt - 5,
          now <= ticket.expiresAt else {
        return false
    }
    return true
}

func socketAddress() -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { buf in
        for (i, byte) in socketPath.utf8.enumerated() {
            buf[i] = byte
        }
    }
    return address
}

func withAddress<T>(_ a: inout sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
}

func setSocketTimeout(_ fd: Int32, _ seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
}

func sendData(_ d: Data, _ fd: Int32) -> Bool {
    d.withUnsafeBytes { p in
        guard let base = p.baseAddress else { return d.isEmpty }
        var sent = 0
        while sent < d.count {
            let n = Darwin.write(fd, base.advanced(by: sent), d.count - sent)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
}

enum ReceiveLineOutcome: Equatable {
    case line(Data)
    case closedImmediately
    case timedOut
    case failed
}

/// Buffered line reader with a strict monotonic total deadline (prevents Slowloris DoS)
/// that distinguishes immediate peer EOF (e.g. rejected connection) from timeout.
func receiveLineDetailed(_ fd: Int32, limit: Int = 16384, totalTimeout: Double = 5.0) -> ReceiveLineOutcome {
    guard limit > 0, totalTimeout > 0 else { return .failed }
    let deadline = ProcessInfo.processInfo.systemUptime + totalTimeout
    var data = Data()
    data.reserveCapacity(min(limit, 1024))
    var buffer = [UInt8](repeating: 0, count: 4096)

    while true {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { return .timedOut }

        let timeoutMs = Int32(max(1, min(Double(Int32.max), ceil(remaining * 1000.0))))
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let pollResult = Darwin.poll(&pfd, 1, timeoutMs)
        if pollResult < 0 {
            if errno == EINTR { continue }
            return .failed
        }
        if pollResult == 0 {
            return .timedOut
        }
        if (pfd.revents & Int16(POLLNVAL)) != 0 {
            return .failed
        }

        let remainingCapacity = limit - data.count
        let maxRead = min(buffer.count, remainingCapacity + 1)

        // Use MSG_PEEK on sockets so we consume bytes strictly up to '\n' without over-reading.
        let peeked = buffer.withUnsafeMutableBytes { raw -> ssize_t in
            Darwin.recv(fd, raw.baseAddress, maxRead, MSG_PEEK)
        }

        if peeked < 0 {
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK { continue }
            if err == ECONNRESET && data.isEmpty { return .closedImmediately }
            if err == ENOTSOCK {
                // Fallback for non-socket descriptors (e.g. pipes in tests): buffered read.
                let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                    Darwin.read(fd, raw.baseAddress, maxRead)
                }
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    return .failed
                }
                if n == 0 { return data.isEmpty ? .closedImmediately : .failed }
                if let newlineIndex = buffer[0..<n].firstIndex(of: 10) {
                    if data.count + newlineIndex > limit { return .failed }
                    data.append(contentsOf: buffer[0..<newlineIndex])
                    return .line(data)
                }
                if data.count + n > limit { return .failed }
                data.append(contentsOf: buffer[0..<n])
                continue
            }
            return .failed
        }

        if peeked == 0 {
            return data.isEmpty ? .closedImmediately : .failed
        }

        let slice = buffer[0..<peeked]
        let consumeCount: Int
        let foundNewline: Bool
        if let newlineIndex = slice.firstIndex(of: 10) {
            if data.count + newlineIndex > limit { return .failed }
            consumeCount = newlineIndex + 1
            foundNewline = true
        } else {
            if data.count + peeked > limit { return .failed }
            consumeCount = peeked
            foundNewline = false
        }

        // Drain the exact consumed byte count from the socket buffer.
        var drained = 0
        while drained < consumeCount {
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                Darwin.read(fd, raw.baseAddress!.advanced(by: drained), consumeCount - drained)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return .failed }
            drained += n
        }

        if foundNewline {
            data.append(contentsOf: buffer[0..<(consumeCount - 1)])
            return .line(data)
        }
        data.append(contentsOf: buffer[0..<consumeCount])
    }
}

/// Buffered line reader with a strict monotonic total deadline (prevents Slowloris DoS).
func receiveLine(_ fd: Int32, limit: Int = 16384, totalTimeout: Double = 5.0) -> Data? {
    if case .line(let data) = receiveLineDetailed(fd, limit: limit, totalTimeout: totalTimeout) {
        return data
    }
    return nil
}

struct VerifiedPeer: Equatable {
    let uid: uid_t
    let isDeveloperIDSigned: Bool
}

/// Derives the companion main app bundle identifier from a helper bundle identifier
/// (e.g. `com.acme.mountbridge.ntfs.helper` -> `com.acme.mountbridge.app`).
func derivedAppBundleIdentifier(from bundleID: String?) -> String? {
    guard let bundleID, !bundleID.isEmpty else { return nil }
    for suffix in [".ntfs.helper", ".helper"] where bundleID.hasSuffix(suffix) {
        let prefix = String(bundleID.dropLast(suffix.count))
        if !prefix.isEmpty {
            return prefix + ".app"
        }
    }
    return bundleID
}

private func isSafeRequirementToken(_ value: String) -> Bool {
    !value.isEmpty
        && value.count <= 128
        && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
}

let weakeningEntitlementKeys: [String] = [
    "com.apple.security.get-task-allow",
    "com.apple.security.cs.disable-library-validation",
    "com.apple.security.cs.allow-dyld-environment-variables",
    "com.apple.security.cs.debugger",
    "com.apple.security.cs.disable-executable-page-protection",
]

func hasWeakeningEntitlements(_ entitlements: [String: Any]?) -> Bool {
    guard let entitlements else { return false }
    for key in weakeningEntitlementKeys {
        guard let value = entitlements[key] else { continue }
        if let boolVal = value as? Bool {
            if boolVal { return true }
        } else if let numVal = value as? NSNumber {
            if numVal.boolValue { return true }
        } else {
            return true
        }
    }
    return false
}

/// Builds the explicit `SecRequirement` string pinning Apple Developer ID Application
/// certificate OIDs and exact Team ID (`subject.OU`) for self-verification and staged tools.
func developerIDToolRequirementString(teamID: String) -> String? {
    guard isSafeRequirementToken(teamID) else { return nil }
    return "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = \"\(teamID)\""
}

/// Builds the explicit `SecRequirement` string enforced for Developer ID peers.
func helperPeerRequirementString(
    teamID: String,
    helperBundleID: String? = Bundle.main.bundleIdentifier
) -> String? {
    guard isSafeRequirementToken(teamID) else { return nil }
    var identifiers: [String] = [
        "io.github.mountbridge.app",
        "local.mountbridge.app",
    ]
    if let derived = derivedAppBundleIdentifier(from: helperBundleID),
       isSafeRequirementToken(derived),
       !identifiers.contains(derived) {
        identifiers.append(derived)
    }
    let idClause = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
    return "anchor apple generic and (\(idClause)) and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = \"\(teamID)\""
}

private let cachedSelfTeamIdentifier: String? = {
    var selfCode: SecCode?
    guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess,
          let selfCode,
          SecCodeCheckValidity(selfCode, SecCSFlags(), nil) == errSecSuccess else {
        return nil
    }
    var selfStatic: SecStaticCode?
    guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &selfStatic) == errSecSuccess,
          let selfStatic else {
        return nil
    }
    var selfInfoCF: CFDictionary?
    let infoFlags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
    guard SecCodeCopySigningInformation(selfStatic, infoFlags, &selfInfoCF) == errSecSuccess,
          let dict = selfInfoCF as? [String: Any] else {
        return nil
    }
    let sigFlags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
    guard (sigFlags & SecCodeSignatureFlags.adhoc.rawValue) == 0 else {
        return nil
    }
    guard let teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String,
          let reqString = developerIDToolRequirementString(teamID: teamID) else {
        return nil
    }
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(reqString as CFString, SecCSFlags(), &requirement) == errSecSuccess,
          let requirement,
          SecStaticCodeCheckValidity(selfStatic, SecCSFlags(), requirement) == errSecSuccess else {
        return nil
    }
    return teamID
}()

func currentProcessTeamIdentifier() -> String? {
    cachedSelfTeamIdentifier
}

extension AppIdentity {
    static var isDeveloperIDSigned: Bool {
        currentProcessTeamIdentifier() != nil
    }
}

/// Validates whether an ad-hoc/dev peer executable path is allowed to talk to MountBridgeHelper.
func isAllowedAdHocPeerPath(_ path: String, allowTestPath: Bool) -> Bool {
    guard !path.isEmpty,
          !path.utf8.contains(0),
          path.hasPrefix("/"),
          !path.contains("//"),
          !path.contains("/../"),
          !path.hasSuffix("/.."),
          !path.contains("/./"),
          !path.hasSuffix("/.") else {
        return false
    }
    if path == "/Applications/MountBridge.app/Contents/MacOS/MountBridge" {
        return true
    }
    if allowTestPath && path.contains("/.build/") {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let allowedTestPrefixes = [
            "MountBridge",
            "NTFSTests",
            "CoreTests",
            "EjectionTests",
            "FormatTests",
            "MaintenanceTests",
            "RecoveryTests",
        ]
        if allowedTestPrefixes.contains(where: { filename.hasPrefix($0) }) {
            return true
        }
    }
    return false
}

/// Cryptographically authenticates an IPC peer connected to MountBridgeHelper via LOCAL_PEERTOKEN
/// and Security.framework. In Developer ID builds, enforces an explicit `SecRequirement` matching
/// Apple generic anchor, exact TeamIdentifier (`subject.OU`), non-ad-hoc signature, and allowed
/// bundle IDs. In ad-hoc dev builds, resolves the peer path via `SecCodeCopyPath` (never PID-based
/// `proc_pidpath`) and restricts peer executables to `/Applications/MountBridge.app/Contents/MacOS/MountBridge`
/// (or explicit `.build/` test binaries when `allowAdHocTestPath == true`).
func verifyHelperPeer(fd: Int32, allowAdHocTestPath: Bool = false) -> VerifiedPeer? {
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0 else { return nil }

    if allowAdHocTestPath {
        guard uid == geteuid() else { return nil }
    } else {
        var console = stat()
        guard stat("/dev/console", &console) == 0,
              uid == console.st_uid,
              uid >= 501 else {
            return nil
        }
    }

    var token = audit_token_t()
    var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLen) == 0,
          tokenLen == socklen_t(MemoryLayout<audit_token_t>.size),
          token.val.1 == uid else {
        return nil
    }

    var peerPID: pid_t = 0
    var pidLen = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen) == 0,
          peerPID > 0,
          UInt32(bitPattern: peerPID) == token.val.5 else {
        return nil
    }

    let tokenData = withUnsafeBytes(of: &token) { Data($0) }
    let attributes: NSDictionary = [kSecGuestAttributeAudit: tokenData]
    var guestCode: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &guestCode) == errSecSuccess,
          let guestCode else {
        return nil
    }

    var guestStatic: SecStaticCode?
    guard SecCodeCopyStaticCode(guestCode, SecCSFlags(), &guestStatic) == errSecSuccess,
          let guestStatic else {
        return nil
    }

    let signingInfoFlags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))

    if let selfTeamID = currentProcessTeamIdentifier() {
        // Production Developer ID build: enforce explicit SecRequirement via SecCodeCheckValidity
        // (checks live CS_VALID + static integrity + Apple Developer ID OIDs + Team ID + bundle ID).
        guard let reqString = helperPeerRequirementString(teamID: selfTeamID) else {
            return nil
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(reqString as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement,
              SecCodeCheckValidity(guestCode, SecCSFlags(), requirement) == errSecSuccess else {
            return nil
        }

        // Query dynamic + signing info on the live SecCode (polymorphic SecStaticCodeRef per SecCode.h).
        var guestInfoCF: CFDictionary?
        let dynamicInfoFlags = SecCSFlags(rawValue: UInt32(kSecCSDynamicInformation | kSecCSSigningInformation))
        guard SecCodeCopySigningInformation(unsafeBitCast(guestCode, to: SecStaticCode.self), dynamicInfoFlags, &guestInfoCF) == errSecSuccess,
              let guestInfo = guestInfoCF as? [String: Any] else {
            return nil
        }

        let guestFlags = (guestInfo[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        guard (guestFlags & SecCodeSignatureFlags.adhoc.rawValue) == 0,
              (guestFlags & SecCodeSignatureFlags.runtime.rawValue) != 0 else {
            return nil
        }

        guard let status = (guestInfo[kSecCodeInfoStatus as String] as? NSNumber)?.uint32Value,
              (status & SecCodeStatus.valid.rawValue) != 0,
              (status & SecCodeSignatureFlags.runtime.rawValue) != 0,
              (status & 0x00002000) != 0, // CS_REQUIRE_LV
              (status & 0x00000004) == 0, // !CS_GET_TASK_ALLOW
              (status & SecCodeStatus.debugged.rawValue) == 0 else {
            return nil
        }

        if guestInfo[kSecCodeInfoEntitlements as String] != nil,
           guestInfo[kSecCodeInfoEntitlementsDict as String] == nil {
            return nil
        }
        let entitlements = guestInfo[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        guard !hasWeakeningEntitlements(entitlements) else {
            return nil
        }

        let peerTeamID = guestInfo[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
        let peerID = guestInfo[kSecCodeInfoIdentifier as String] as? String ?? ""
        var allowedIDs: Set<String> = [
            "io.github.mountbridge.app",
            "local.mountbridge.app",
        ]
        if let derived = derivedAppBundleIdentifier(from: Bundle.main.bundleIdentifier) {
            allowedIDs.insert(derived)
        }
        guard peerTeamID == selfTeamID, allowedIDs.contains(peerID) else {
            return nil
        }
        return VerifiedPeer(uid: uid, isDeveloperIDSigned: true)
    }

    // Ad-hoc / development build: obtain code path strictly from the audit-token-bound SecStaticCode.
    var pathURL: CFURL?
    guard SecCodeCopyPath(guestStatic, SecCSFlags(), &pathURL) == errSecSuccess,
          let resolvedURL = pathURL as URL? else {
        return nil
    }
    var peerPath = resolvedURL.path
    if peerPath == "/Applications/MountBridge.app" {
        var guestInfoCF: CFDictionary?
        if SecCodeCopySigningInformation(guestStatic, signingInfoFlags, &guestInfoCF) == errSecSuccess,
           let guestInfo = guestInfoCF as? [String: Any],
           let mainExec = guestInfo[kSecCodeInfoMainExecutable as String] as? URL,
           mainExec.path == "/Applications/MountBridge.app/Contents/MacOS/MountBridge" {
            peerPath = mainExec.path
        }
    }

    guard isAllowedAdHocPeerPath(peerPath, allowTestPath: allowAdHocTestPath) else {
        return nil
    }
    if !allowAdHocTestPath {
        guard SecCodeCheckValidity(guestCode, SecCSFlags(), nil) == errSecSuccess else {
            return nil
        }
    }
    return VerifiedPeer(uid: uid, isDeveloperIDSigned: false)
}

final class DeviceLockPool {
    private let tableLock = NSLock()
    private var locks: [String: NSLock] = [:]

    func lock(for key: String) -> NSLock {
        tableLock.lock()
        defer { tableLock.unlock() }
        if let existing = locks[key] {
            return existing
        }
        let created = NSLock()
        locks[key] = created
        return created
    }

    func withLock<T>(for key: String, _ body: () throws -> T) rethrows -> T {
        let deviceLock = lock(for: key)
        deviceLock.lock()
        defer { deviceLock.unlock() }
        return try body()
    }
}

func helperCall(_ request: Request, timeout: Int = 120) -> Reply {
    var req = request
    if req.language == nil {
        req.language = L10n.resolvedLanguageCode
    }
    let tracked = req.action != "status"
    if tracked {
        helperActivityLock.lock()
        activeHelperOps += 1
        helperActivityLock.unlock()
    }
    defer {
        if tracked {
            helperActivityLock.lock()
            activeHelperOps = max(0, activeHelperOps - 1)
            helperActivityLock.unlock()
        }
    }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        return Reply(
            ok: false,
            message: L("helper.connect.socket_failed", "Could not open helper connection."),
            code: ReplyCode.notStarted
        )
    }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

    var keepOpen = false
    defer {
        if !keepOpen { close(fd) }
    }

    setSocketTimeout(fd, timeout)
    var address = socketAddress()
    guard withAddress(&address, { Darwin.connect(fd, $0, $1) }) == 0 else {
        return Reply(
            ok: false,
            message: L("helper.connect.not_started", "NTFS helper service is not running. Open NTFS Settings to set up the service."),
            notStarted: true,
            code: ReplyCode.notStarted
        )
    }

    var peerUID: uid_t = 1
    var peerGID: gid_t = 1
    guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == 0 else {
        return Reply(
            ok: false,
            message: L("helper.connect.peer_unverified", "NTFS: could not verify the privileged system helper."),
            code: ReplyCode.permissionRequired
        )
    }

    let unknown = Reply(
        ok: false,
        message: L("helper.connect.no_reply", "No response from the NTFS helper. Operation state is unknown; refresh the list and do not disconnect the drive yet."),
        uncertain: true,
        code: ReplyCode.uncertain
    )

    let peerRejected = Reply(
        ok: false,
        message: L("helper.connect.peer_unverified", "NTFS: could not verify the privileged system helper."),
        uncertain: false,
        code: ReplyCode.permissionRequired
    )

    guard let encoded = try? JSONEncoder().encode(req) else {
        return unknown
    }
    if !sendData(encoded + Data([10]), fd) {
        let err = errno
        if err == EPIPE || err == ECONNRESET {
            return peerRejected
        }
        return unknown
    }

    switch receiveLineDetailed(fd, limit: 65536, totalTimeout: Double(max(1, timeout))) {
    case .line(let data):
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            return unknown
        }
        return reply
    case .closedImmediately:
        // Peer closed the socket immediately without sending bytes (e.g. ad-hoc app
        // launched outside /Applications or signature mismatch). Never hang UI or spawn a drain thread.
        return peerRejected
    case .timedOut:
        // Legacy pre-2.0 helper could terminate on SIGPIPE when replying to a closed socket;
        // keep the descriptor open briefly in the background so an old helper can finish cleanly.
        keepOpen = true
        DispatchQueue.global(qos: .utility).async {
            setSocketTimeout(fd, 60)
            _ = receiveLine(fd, limit: 65536, totalTimeout: 60.0)
            close(fd)
        }
        return unknown
    case .failed:
        return unknown
    }
}
