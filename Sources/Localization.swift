// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

enum AppLanguage: String, CaseIterable, Identifiable, Codable {
    case system
    case en
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case es
    case hi
    case ar
    case ptBR = "pt-BR"
    case ptPT = "pt-PT"
    case bn
    case ru
    case ja
    case de
    case fr
    case ko
    case it
    case tr
    case vi
    case pl
    case nl
    case id
    case th
    case fa
    case ur
    case he
    case sv
    case da
    case nb
    case fi
    case cs
    case ro
    case hu
    case el
    case sk
    case bg
    case hr
    case sr
    case ca
    case ms
    case fil
    case ta
    case te
    case mr
    case gu
    case kn
    case ml
    case pa
    case sw
    case kk
    case lt
    case lv

    var id: String { rawValue }

    static let supportedLanguageCodes: [String] = allCases
        .filter { $0 != .system }
        .map(\.rawValue)

    static let rtlCodes: Set<String> = ["ar", "fa", "ur", "he"]

    var isRTL: Bool {
        Self.rtlCodes.contains(rawValue)
    }

    var displayName: String {
        switch self {
        case .system: return L("lang.system", "System Default")
        case .en: return "English"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .es: return "Español"
        case .hi: return "हिन्दी"
        case .ar: return "العربية"
        case .ptBR: return "Português (Brasil)"
        case .ptPT: return "Português (Portugal)"
        case .bn: return "বাংলা"
        case .ru: return "Русский"
        case .ja: return "日本語"
        case .de: return "Deutsch"
        case .fr: return "Français"
        case .ko: return "한국어"
        case .it: return "Italiano"
        case .tr: return "Türkçe"
        case .vi: return "Tiếng Việt"
        case .pl: return "Polski"
        case .nl: return "Nederlands"
        case .id: return "Bahasa Indonesia"
        case .th: return "ไทย"
        case .fa: return "فارسی"
        case .ur: return "اردو"
        case .he: return "עברית"
        case .sv: return "Svenska"
        case .da: return "Dansk"
        case .nb: return "Norsk Bokmål"
        case .fi: return "Suomi"
        case .cs: return "Čeština"
        case .ro: return "Română"
        case .hu: return "Magyar"
        case .el: return "Ελληνικά"
        case .sk: return "Slovenčina"
        case .bg: return "Български"
        case .hr: return "Hrvatski"
        case .sr: return "Српски"
        case .ca: return "Català"
        case .ms: return "Bahasa Melayu"
        case .fil: return "Filipino"
        case .ta: return "தமிழ்"
        case .te: return "తెలుగు"
        case .mr: return "मराठी"
        case .gu: return "ગુજરાતી"
        case .kn: return "ಕನ್ನಡ"
        case .ml: return "മലയാളം"
        case .pa: return "ਪੰਜਾਬੀ"
        case .sw: return "Kiswahili"
        case .kk: return "Қазақша"
        case .lt: return "Lietuvių"
        case .lv: return "Latviešu"
        }
    }
}

enum L10n {
    static let userDefaultsKey = "appLanguage"
    private static let threadLanguageKey = "MountBridge.L10n.ThreadLanguage"
    private static let cacheLock = NSLock()
    private static var bundleCache: [String: Bundle] = [:]
    private static let missingSentinel = "\u{0007}__MOUNTBRIDGE_L10N_MISSING__\u{0007}"
    private static let supportedCodeSet = Set(AppLanguage.supportedLanguageCodes)

    static var overrideLanguage: AppLanguage {
        get {
            guard let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
                  let lang = AppLanguage(rawValue: raw) else {
                return .system
            }
            return lang
        }
        set {
            if newValue == .system {
                UserDefaults.standard.removeObject(forKey: userDefaultsKey)
            } else {
                UserDefaults.standard.set(newValue.rawValue, forKey: userDefaultsKey)
            }
        }
    }

    static func resolveSystemLanguageCode(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        for pref in preferredLanguages {
            let lower = pref.lowercased()
            if lower == "sr" || lower.hasPrefix("sr-") || lower.hasPrefix("sr_") {
                return "sr"
            }
            if let matched = Bundle.preferredLocalizations(
                from: AppLanguage.supportedLanguageCodes,
                forPreferences: [pref]
            ).first, supportedCodeSet.contains(matched) {
                // Only accept non-English fallback if the preference actually matches English
                // or matched another supported language.
                if matched != "en" || lower == "en" || lower.hasPrefix("en-") || lower.hasPrefix("en_") {
                    return matched
                }
            }
        }
        return "en"
    }

    static var resolvedLanguageCode: String {
        if let threadCode = Thread.current.threadDictionary[threadLanguageKey] as? String,
           supportedCodeSet.contains(threadCode) {
            return threadCode
        }
        let chosen = overrideLanguage
        if chosen != .system {
            return chosen.rawValue
        }
        return resolveSystemLanguageCode()
    }

    static var isRTL: Bool {
        AppLanguage.rtlCodes.contains(resolvedLanguageCode)
    }

    static func withLanguage<T>(_ language: AppLanguage, _ body: () throws -> T) rethrows -> T {
        if language == .system {
            let previous = overrideLanguage
            overrideLanguage = .system
            defer { overrideLanguage = previous }
            return try body()
        }
        return try withLanguageCode(language.rawValue, body)
    }

    /// Thread-safe scoped language override (safe for concurrent helper IPC threads and tests).
    static func withLanguageCode<T>(_ code: String?, _ body: () throws -> T) rethrows -> T {
        guard let code, supportedCodeSet.contains(code) else {
            return try body()
        }
        let dict = Thread.current.threadDictionary
        let previous = dict[threadLanguageKey]
        dict[threadLanguageKey] = code
        defer {
            if let previous {
                dict[threadLanguageKey] = previous
            } else {
                dict.removeObject(forKey: threadLanguageKey)
            }
        }
        return try body()
    }

    /// Verifies that a localization `.strings` file is a root-owned, non-group/world-writable
    /// regular file whose entire ancestor chain from `/` is root-owned and non-writable by
    /// group/other (strictly accounting for macOS `/var -> private/var` and `/private/var/run`).
    /// Does not require execute permissions (`+x`), since `.strings` files are data files.
    static func isTrustedRootOwnedLocalizationFile(at path: String) -> Bool {
        guard !path.isEmpty,
              !path.utf8.contains(0),
              path.hasPrefix("/"),
              path != "/",
              !path.hasSuffix("/"),
              !path.contains("//") else {
            return false
        }

        let normalizedPath: String
        if path.hasPrefix("/var/") {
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
              (fileStat.st_mode & 0o022) == 0 else {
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

    private static func localizedBundle(for code: String) -> Bundle? {
        cacheLock.lock()
        if let cached = bundleCache[code] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var candidates: [String] = []
        if let path = Bundle.main.path(forResource: code, ofType: "lproj") {
            candidates.append(path)
        }
        // When running as MountBridgeHelper inside MountBridge NTFS.app or NTFSPayload,
        // also inspect parent MountBridge.app/Contents/Resources if present.
        let mainURL = Bundle.main.bundleURL
        if mainURL.lastPathComponent == "MountBridge NTFS.app" {
            let parentResources = mainURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            candidates.append(parentResources.appendingPathComponent("\(code).lproj").path)
        }

        let runningAsRoot = (getuid() == 0)
        for path in candidates {
            if runningAsRoot {
                let stringsPath = (path as NSString).appendingPathComponent("Localizable.strings")
                guard isTrustedRootOwnedLocalizationFile(at: stringsPath) else {
                    continue
                }
            }
            if let bundle = Bundle(path: path) {
                cacheLock.lock()
                bundleCache[code] = bundle
                cacheLock.unlock()
                return bundle
            }
        }
        return nil
    }

    static func tr(_ key: String, fallback: String? = nil, _ args: CVarArg...) -> String {
        tr(key, fallback: fallback, arguments: args)
    }

    static func tr(_ key: String, fallback: String? = nil, arguments: [CVarArg]) -> String {
        let code = resolvedLanguageCode
        let template = resolveTemplate(forKey: key, languageCode: code, fallback: fallback)
        guard !arguments.isEmpty else {
            return template
        }
        return String(format: template, locale: Locale(identifier: code), arguments: arguments)
    }

    private static func resolveTemplate(forKey key: String, languageCode code: String, fallback: String?) -> String {
        if let bundle = localizedBundle(for: code) {
            let localized = bundle.localizedString(forKey: key, value: missingSentinel, table: nil)
            if localized != missingSentinel {
                return localized
            }
        }
        if code == "ru", let builtIn = builtinRussianStrings[key] {
            return builtIn
        }
        if let builtIn = builtinEnglishStrings[key] {
            return builtIn
        }
        return fallback ?? key
    }

    // Built-in English fallback table ensures standalone CLI tests and MountBridgeHelper
    // (which run outside an .app bundle) always resolve complete English strings.
    private static let builtinEnglishStrings: [String: String] = [
        "lang.system": "System Default",
        "volume.no_data_partitions": "No data partitions",
        "volume.linux_driver_needed": "Linux · driver required",
        "volume.format_unrecognized": "Unrecognized format",
        "access.locked": "Locked",
        "access.unmounted": "Not Mounted",
        "ntfs.legacy.conflict": "DiskPilot still has an NTFS connection for this volume. Close open files and safely eject the drive in DiskPilot. If DiskPilot is gone, save your work and restart your Mac. Then refresh the drive list.",
        "access.checking": "Checking Access",
        "access.read_only": "Read-Only",
        "access.read_write": "Read & Write",
        "core.inventory.timeout": "macOS did not respond to the drive list request. Refresh the list to try again.",
        "core.inventory.partial_notice": "macOS is still initializing some drives. APFS and complex volumes will appear once ready.",
        "core.explain.timeout": "Timed out waiting for macOS. The operation may still be running in the background. Refresh the list and do not unplug the drive yet.",
        "core.explain.busy": "The drive is in use. Wait for file transfers to finish, close files or apps using the drive, and try again. No force unmount was attempted.\n%@",
        "core.explain.ntfs_dirty": "This NTFS volume was not cleanly shut down by Windows or contains file system errors, so write access is disabled. Shut down Windows completely; if errors persist, back up your files and check the drive in Windows.\n%@",
        "core.explain.failed_code": "Operation failed (code %d). Refresh the drive list.",
        "core.da.unavailable": "Device unavailable",
        "core.da.unconfirmed": "macOS has not confirmed unmount yet",
        "helper.service.enabled": "Enabled",
        "helper.service.requires_approval": "Needs approval in System Settings",
        "helper.service.not_registered": "Not installed",
        "helper.service.not_found": "Service definition missing",
        "helper.connect.socket_failed": "Could not connect to the NTFS service.",
        "helper.connect.not_started": "The NTFS service is not running. Open the NTFS Setup Wizard to install it.",
        "helper.connect.peer_unverified": "NTFS: could not verify the background service.",
        "helper.connect.no_reply": "No response from the NTFS service. Operation state is unknown; refresh the list and do not unplug the drive yet.",
        "ntfs.service.busy": "The NTFS service is currently performing a disk operation…",
        "ntfs.service.update_required": "An older version of the NTFS service is installed (v%d required). Update the NTFS service to continue.",
        "ntfs.service.setup_required": "NTFS: service setup required",
        "ntfs.status.local_ready": "NTFS: write driver ready; access is verified for each volume.",
        "ntfs.status.fuset_missing": "NTFS write driver is not configured. Enable the MountBridge FSKit extension (macOS 15.4 or later) or install FUSE-T.",
        "ntfs.status.fskit_ready": "NTFS: MountBridge FSKit extension is installed; enable it in System Settings → General → Login Items & Extensions → File System Extensions.",
        "ntfs.status.missing_components": "NTFS write components are missing.",
        "ntfs.prune_undo.ok": "Old recovery backups removed.",
        "ntfs.cache.safe": "Safe (Strict Durability)",
        "ntfs.cache.fast": "Fast (Write-Back Cache)",
        "ntfs.backend.unavailable": "NTFS write access is temporarily unavailable because macOS could not start the NTFS write driver. Built-in read-only access is used when available. Retries remain paused until macOS or the driver is updated, or you restart your Mac.",
        "ntfs.permission.denied": "macOS denied MountBridge NTFS access to the drive. Enable Full Disk Access for MountBridge NTFS in System Settings → Privacy & Security → Full Disk Access. Then refresh the drive list in MountBridge and choose “Enable Write”.",
        "ntfs.driver.already_running": "An NTFS operation is already running for this volume. Refresh the list.",
        "ntfs.driver.mounted_rw": "NTFS volume mounted for reading and writing.",
        "ntfs.driver.mounted_ro": "NTFS volume mounted read-only.",
        "ntfs.driver.mount_failed": "NTFS mount failed. %@",
        "ntfs.driver.unconfirmed": "NTFS mount status is not confirmed yet. Refresh the list and do not unplug the drive.",
        "ntfs.driver.timeout": "macOS did not confirm the NTFS mount. %@",
        "ntfs.driver.launch_failed": "Could not start the NTFS driver: %@",
        "ntfs.driver.fskit_error": "macOS could not start the file system extension. Check File System Extensions in System Settings; if it is already enabled, save your work and restart your Mac.\n%@",
        "ntfs.mount.invalid_target": "NTFS: the drive changed or is not eligible for write access.",
        "ntfs.mount.already_rw": "This NTFS volume is already mounted for reading and writing.",
        "ntfs.mount.no_token": "Could not verify a safe NTFS mount identifier.",
        "ntfs.mount.driver_running": "%@\nThe NTFS driver is still running; remount paused.",
        "ntfs.mount.device_changed": "%@\nThe drive changed; recovery stopped.",
        "ntfs.mount.current_access": "%@\nCurrent access: %@.",
        "ntfs.mount.ro_fallback_ok": "%@\nDrive mounted read-only; you can copy files to your Mac.",
        "ntfs.mount.ro_unconfirmed": "%@\nRead-only mode was not confirmed; remount paused.",
        "ntfs.mount.ro_failed": "%@\nRead-only mount: %@",
        "ntfs.mount.prepare_local_failed": "%@\nCould not prepare the mount folder.",
        "ntfs.mount.register_unconfirmed": "Volume mounted, but device state could not be confirmed. Do not unplug the drive.",
        "ntfs.mount.ro_helper_ok": "%@\nNTFS mounted read-only via the helper driver.",
        "ntfs.mount.ro_both_failed": "%@\nSystem read-only: %@\nMountBridge driver: %@",
        "ntfs.mount.request_in_progress": "An NTFS request is still in progress. Refresh the list.",
        "ntfs.mount.path_busy": "The previous NTFS connection is still in use. Close its files and windows, refresh the drive list, then try again.",
        "ntfs.mount.preflight_blocked": "NTFS write access was blocked by the safety check. %@",
        "ntfs.mount.changed_during_check": "The drive changed during the NTFS safety check.",
        "ntfs.mount.changed_before_mount": "Drive state changed before mounting NTFS.",
        "ntfs.mount.prepare_failed": "Could not prepare the NTFS mount folder.",
        "ntfs.journal.progress": "Clearing the NTFS journal… Continuing automatically.",
        "ntfs.journal.progress_detail": "Clearing the NTFS journal… %@",
        "ntfs.handle.invalid_action": "Unsupported or invalid NTFS service command.",
        "ntfs.handle.not_external": "NTFS: selected volume is not an eligible external physical drive.",
        "ntfs.unmount.no_receipt": "Could not verify an active NTFS mount for this drive.",
        "ntfs.unmount.other_volume": "Another volume was detected at the mount point.",
        "ntfs.unmount.ok": "NTFS volume unmounted.",
        "ntfs.unmount.draining": "The NTFS driver is still finishing write-back. Do not unplug the drive yet.",
        "ntfs.journal.note.replay": "Windows did not cleanly finish writing to this drive. MountBridge replayed its pending NTFS journal entries (blocks updated: %lld) and verified the volume. A rollback recovery backup was saved.",
        "ntfs.journal.note.clear": "The NTFS journal was damaged and contained no pending Windows data. MountBridge cleared it automatically; your files were not modified.",
        "ntfs.handoff.unmount_failed": "Could not release the system read-only NTFS mount. %@",
        "ntfs.handoff.device_changed": "The drive changed after unmount; NTFS write mount was not started.",
        "ntfs.handoff.unmount_unconfirmed": "macOS has not confirmed volume unmount yet. Remount paused; do not unplug the drive.",
        "format.kind.ntfs.subtitle": "Windows and Mac (via MountBridge) · any file size · best for Windows drives",
        "format.kind.exfat.subtitle": "Windows and Mac without extra drivers · any file size",
        "format.kind.apfs.subtitle": "Mac only (SSD and flash drives) · fastest performance and snapshots",
        "format.kind.jhfs.subtitle": "Compatible with older Macs and Time Machine",
        "format.kind.fat32.subtitle": "Legacy TVs, consoles, and car stereos · max 4 GB file size",
        "format.hint.ntfs": "Up to 32 characters, excluding \\ / : * ? \" < > | and a leading “-”",
        "format.hint.exfat": "Up to 11 characters (exFAT limit), excluding \\ / : * ? \" < > | and a leading “-”",
        "format.hint.fat32": "Up to 11 ASCII characters (A–Z, 0–9, space, - _), no leading “-”",
        "format.hint.apple": "Up to 255 UTF-8 bytes, excluding : / and a leading “-”",
        "format.scheme.gpt.title": "GPT (Recommended)",
        "format.scheme.mbr.title": "MBR (Legacy TVs · up to 2 TB)",
        "format.scheme.gpt.subtitle": "Standard for Mac and Windows · supports drives of any size",
        "format.scheme.mbr.subtitle": "Only for older TVs and media players · drives up to 2 TB",
        "format.label.empty": "Enter a volume name.",
        "format.label.control_chars": "Volume name cannot contain control characters.",
        "format.label.no_leading_dash": "Volume name cannot start with a hyphen “-”.",
        "format.label.ntfs_too_long": "NTFS volume name cannot exceed 32 characters.",
        "format.label.ntfs_forbidden": "NTFS volume name cannot contain \\ / : * ? \" < > |",
        "format.label.exfat_too_long": "exFAT volume name cannot exceed 11 characters.",
        "format.label.exfat_forbidden": "exFAT volume name cannot contain \\ / : * ? \" < > |",
        "format.label.fat32_too_long": "FAT32 volume name cannot exceed 11 characters.",
        "format.label.fat32_forbidden": "FAT32 allows only ASCII letters A–Z, digits, space, - and _.",
        "format.label.apple_too_long": "Volume name is too long (maximum 255 UTF-8 bytes).",
        "format.label.apple_forbidden": "Volume name cannot contain / or :.",
        "format.target.invalid_id": "Invalid physical disk identifier.",
        "format.target.internal": "Internal drives are protected from formatting.",
        "format.target.not_physical": "Formatting is only available for external physical drives.",
        "format.target.startup": "The startup disk is protected from formatting.",
        "format.target.read_only": "This drive is write-protected.",
        "format.target.invalid_size": "Could not confirm the physical drive size.",
        "format.target.system_partition": "A system volume was detected on this drive; formatting is not allowed.",
        "format.error.missing_tools": "Built-in NTFS formatting components were not found. Reinstall MountBridge.",
        "format.error.ack_required": "Confirm that you want to erase all data on the drive.",
        "format.error.confirm_id": "Enter the exact disk identifier (%@) to confirm.",
        "format.error.invalid_label": "Invalid volume name.",
        "format.error.scheme_unsupported": "Partition scheme %@ is not supported for the selected format or drive size.",
        "format.error.disk_missing": "Disk %@ is no longer connected. Operation stopped.",
        "format.error.disk_changed": "The drive changed after opening this window. Close this window and select the drive again.",
        "format.progress.unmounting": "Safely unmounting “%@” via the NTFS service…",
        "format.error.unmount_failed": "Could not safely unmount “%@” before formatting: %@",
        "format.error.changed_before_erase": "The drive changed right before formatting. Operation safely canceled.",
        "format.error.create_log": "Could not create the formatting log.",
        "format.progress.ntfs_helper": "Formatting %@ as NTFS (“%@”) via the NTFS service…",
        "format.progress.ntfs_admin": "Requesting administrator permission and formatting %@ as NTFS (“%@”)…",
        "format.progress.native": "Formatting %@ as %@ (“%@”)…",
        "format.result.cancelled": "Formatting canceled. The drive was not modified.",
        "format.result.fda_required": "macOS denied direct disk access for NTFS formatting. Set up the MountBridge NTFS service and enable Full Disk Access for MountBridge NTFS (or MountBridge) in System Settings → Privacy & Security → Full Disk Access, then try again.",
        "format.result.fda_required_service": "macOS denied MountBridge NTFS helper access to the drive for formatting. Open System Settings → Privacy & Security → Full Disk Access, click “+”, select MountBridge NTFS.app (use Shift+Cmd+G or Copy Path), enable it, and try again.",
        "format.result.failed": "Formatting failed: %@",
        "format.result.unconfirmed_part": "NTFS formatting finished without confirming the new partition. Check the log and drive list.",
        "format.result.ntfs_ok": "Drive “%@” (%@) formatted as NTFS (%@) and passed safety verification.",
        "format.result.native_ok": "Drive “%@” (%@) formatted as %@ (%@).",
        "format.helper.invalid_args": "Invalid NTFS formatting parameters.",
        "format.helper.verify_failed": "Physical drive verification failed before NTFS formatting.",
        "format.helper.mkntfs_missing": "The NTFS formatting component is missing or damaged in the NTFS service. Reinstall the NTFS service.",
        "format.helper.preflight_missing": "The NTFS verification component is missing or damaged in the NTFS service. Reinstall the NTFS service.",
        "format.helper.partition_failed": "Could not verify the new data partition after erasing the drive.",
        "blocker.app_quit": "Requested quit for %@ (PID %d).",
        "blocker.disk_proc_term": "Requested stop for process running on the drive (PID %d).",
        "blocker.app_fallback": "application",
        "eject.blockers.using": "In use by: %@.",
        "eject.blockers.holding": "In use by %@ (PID %@).",
        "eject.blockers.generic": "macOS reports that the drive is in use. The list of active processes may be unavailable.",
        "eject.cancelled": "Ejection wait canceled. Eject the drive again before unplugging the cable.",
        "eject.timeout_10m": "Could not eject the drive within 10 minutes. Close open files and try again. Do not unplug the cable yet.",
        "eject.absent": "The drive was disconnected before ejection completed. Safe removal could not be confirmed.",
        "eject.unavailable": "Could not verify drive status. Ejection stopped; do not unplug the cable yet.",
        "eject.changed": "The drive or its partition layout changed. Ejection stopped; select the drive again.",
        "eject.progress.attempt": "Safely ejecting all partitions · attempt %d…",
        "eject.progress.verifying": "Confirming safe ejection…",
        "eject.ok.absent": "Drive ejected. It is now safe to unplug the cable.",
        "eject.changed.after": "A different drive appeared after ejection. Check the drive list.",
        "eject.ok.unmounted": "macOS confirmed ejection and all volumes are unmounted. It is now safe to unplug the cable.",
        "eject.uncertain.verify": "macOS accepted the request, but safe removal could not be verified. Do not unplug the cable yet.",
        "eject.uncertain.still_present": "macOS accepted the request, but the drive is still visible. Safe removal is not confirmed; do not unplug the cable yet.",
        "eject.progress.retry": "%@ %@ Retrying automatically for up to 10 minutes. If an app asks to save changes, respond in its window.",
        "eject.ntfs.cancelled": "Ejection canceled.",
        "eject.reverify_failed": "Could not re-verify the drive.",
        "eject.stopped": "Ejection wait stopped; do not unplug the cable yet.",
        "maintenance.smart.failing.title": "Drive reports hardware failure",
        "maintenance.smart.failing.detail": "S.M.A.R.T.: %@. Software repair cannot fix physical hardware damage.",
        "maintenance.smart.failing.rec": "Back up important data immediately. If you hear clicking, see disconnects, or get read errors, stop using the drive and contact a data recovery specialist.",
        "ui.button.drive_diagnostics": "Drive Diagnostics…",
        "maintenance_ui.drive_diagnostics": "Drive Diagnostics",
        "maintenance.legacy.title": "DiskPilot connection is blocking this volume",
        "maintenance.legacy.detail": "This is a connection conflict. No NTFS errors have been confirmed.",
        "maintenance.legacy.rec": "Close open files and safely eject the drive in DiskPilot. If DiskPilot is gone, save your work and restart your Mac. Then refresh the drive list.",
        "maintenance.locked.title": "Volume is locked",
        "maintenance.locked.detail": "A password or recovery key is required first.",
        "maintenance.locked.rec": "Unlock the volume in Disk Utility. MountBridge never stores your password.",
        "maintenance.smart.verified": "S.M.A.R.T. reports no failure, though this does not rule out all hardware defects.",
        "maintenance.smart.unavailable": "S.M.A.R.T. is unavailable: hardware health could not be determined.",
        "maintenance.unpartitioned.model_fallback": "external drive",
        "maintenance.unpartitioned.title": "No data partitions on drive",
        "maintenance.unpartitioned.detail": "Physical disk %@ (%@). %@",
        "maintenance.unpartitioned.rec": "If this drive held important data, do not format it — use data recovery tools first. For a blank or new drive, choose Format… in MountBridge.",
        "maintenance.ntfs.scheme": "scheme %@",
        "maintenance.ntfs.bridge": "MountBridge NTFS write access active",
        "maintenance.ntfs.title": "NTFS: check and repair file system in Windows",
        "maintenance.ntfs.rec": "MountBridge automatically replays pending Windows journals (with a rollback backup) and clears empty damaged journals. If chkdsk is required, hibernation is active, or structural errors exist, back up readable files and run chkdsk in Windows.",
        "maintenance.unsupported.title": "This format requires another tool",
        "maintenance.unsupported.detail": "Format: %@. %@",
        "maintenance.unsupported.rec": "For a Linux partition, use Linux and its built-in file system check tools. If files are missing, work on a disk image copy first.",
        "maintenance.overview.title": "Quick health check complete",
        "maintenance.overview.detail": "%@ · %@. %@",
        "maintenance.overview.last_event": "\nLatest event: %@",
        "maintenance.overview.rec": "File system structure and disk surface have not been checked yet. If files are readable, back up important data first, then run a file system check.",
        "maintenance.error.create_log": "Could not create operation log.",
        "maintenance.progress.running": "Operation in progress…",
        "maintenance.outcome.timeout.title": "Operation outcome unknown",
        "maintenance.outcome.timeout.rec": "Do not unplug the drive. Wait for the system operation to complete and refresh the list.",
        "maintenance.outcome.io.title": "I/O errors detected",
        "maintenance.outcome.io.rec": "Back up important data immediately. This may indicate a failing drive, cable, or power supply. Stop reading if errors persist; automatic repair is disabled.",
        "maintenance.outcome.repaired.title": "Repair complete; re-verification passed",
        "maintenance.outcome.verified.title": "File system verification passed",
        "maintenance.outcome.ok.detail": "macOS completed verification with no errors. This check does not test individual files or the entire disk surface.",
        "maintenance.outcome.ok.rec": "Open important files to confirm they are intact and keep a current backup.",
        "maintenance.outcome.blocked.title": "Verification or repair did not run",
        "maintenance.outcome.blocked.rec": "Close open files on the drive. If macOS requires ownership or administrator privileges, use Disk Utility. Repair does not retry automatically.",
        "maintenance.outcome.damaged.title": "Verification found structural errors",
        "maintenance.outcome.damaged.detail": "macOS detected file system corruption. Full details were saved in the verification log.",
        "maintenance.outcome.damaged.rec": "Back up readable files to another drive first. Then you can run file system repair.",
        "maintenance.outcome.ownership.rec": "If macOS requires ownership or administrator privileges, use Disk Utility.",
        "maintenance.outcome.uncertain.title": "Successful completion not confirmed",
        "maintenance.outcome.uncertain.rec": "Review the report. Back up your data and open Disk Utility for further diagnostics.",
        "maintenance.blocked.title": "Operation not started",
        "maintenance.blocked.rec": "Refresh the list and select the drive again.",
        "maintenance.blocked.ineligible": "The drive changed, is locked, or does not support this check.",
        "maintenance.blocked.approval": "Repair requires a recent verification result and explicit acknowledgment of data loss risk.",
        "maintenance.blocked.no_info": "Could not inspect drive status.",
        "maintenance.blocked.read_only": "This drive is write-protected or writable access was not confirmed. Repair was not started.",
        "maintenance.blocked.changed_or_log": "The drive changed or the log file could not be created.",
        "maintenance.progress.repairing": "macOS is repairing the file system. Do not unplug the drive until it finishes.",
        "maintenance.progress.verifying": "macOS is verifying the file system. File access may pause briefly.",
        "maintenance.changed_after.title": "Drive changed after operation",
        "maintenance.changed_after.rec": "Safe state is not confirmed. Refresh the drive list.",
        "maintenance.after_repair_log.title": "Could not create post-repair verification log",
        "maintenance.progress.reverify": "Repair finished. Running an independent re-verification…",
        "maintenance.after_repair_changed.title": "Drive changed; result not confirmed",
        "rescue.rejected.selection": "Select readable files from this volume and a destination folder on another physical drive or on your Mac. Copying did not start.",
        "rescue.rejected.cancelled": "Copy canceled before starting.",
        "rescue.rejected.mkdir": "Could not create destination folder: %@",
        "rescue.stopped.changed": "The drive or destination path changed. Remaining copy operations were stopped.",
        "rescue.error.item_mkdir": "Could not create folder for item %d.",
        "rescue.progress.item": "Saving item %d of %d: %@. The source drive is never modified.",
        "rescue.stopped.partial": "The current item may have been copied only partially.",
        "rescue.error.item_unconfirmed": "Item %d not confirmed: %@",
        "rescue.summary.base": "Copied %d of %d selected items. Failed: %d.",
        "rescue.summary.cancelled_suffix": " Copying stopped; partially copied files were kept.",
        "rescue.summary.disclaimer": "\nThis is a copy of readable files. Deleted files and unreadable sectors were not recovered, and byte-for-byte verification was not performed.",
        "rescue.error.write_report": "Could not write summary report: %@",
        "recovery.ineligible": "The drive changed, is locked, or requires a driver. Mount stopped.",
        "recovery.mounted_status": "“%@”: %@.",
        "recovery.access_unconfirmed": "Access mode is not confirmed yet.",
        "recovery.mount_unconfirmed": "macOS accepted the request, but mount and access mode were not confirmed. Remount paused.",
        "recovery.ntfs_ro_suffix": " NTFS write is unavailable; you can copy files to your Mac.",
        "recovery.ro_fallback": "“%@” was mounted read-only after normal mounting failed. Back up important data.",
        "recovery.ro_fallback_failed": "%@\nRead-only mount: %@",
        "ntfs.status.oss_ro_only": "NTFS is read-only. Update the NTFS service in the setup wizard to install the built-in write driver.",
        "ntfs.status.oss_fuset_no_driver": "FUSE-T is installed on this Mac. Enable the MountBridge FSKit extension on macOS 15.4 or later, or configure a local FUSE-T setup for NTFS write support.",
        "ntfs.status.oss_fuset_no_driver_fskit": "Enable the MountBridge FSKit extension in System Settings → General → Login Items & Extensions → File System Extensions.",
        "format.helper.devid_required": "Administrator authorization is required to format a drive as NTFS.",
        "format.helper.auth_invalid": "Administrator authorization expired or did not match the selected drive. Please try again.",
        "core.da.busy": "The drive is in use. %@",
        "core.da.error": "System disk error (%d): %@",
        "eject.progress.cleaning_metadata": "Removing macOS metadata files…",
        "maintenance.smart.status.failed": "Failed",
        "maintenance.smart.status.failing": "Failing",
        "maintenance.smart.status.unsupported": "Not Supported",
        "ntfs.preflight.busy": "The volume is currently in use or unavailable for verification. Close apps using the drive and try again.",
        "ntfs.preflight.dirty": "Windows marked this NTFS volume for checking. Connect the drive to Windows, run chkdsk, and eject it safely.",
        "ntfs.preflight.fast_startup": "Windows Fast Startup left this volume locked for writing. Restart Windows or disable Fast Startup, then shut down completely.",
        "ntfs.preflight.hibernated": "Windows is in hibernation on this volume. Start Windows, shut it down completely, and reconnect the drive.",
        "ntfs.preflight.pending_log": "This NTFS volume has unfinished Windows journal changes. Open it in Windows and shut down Windows completely before writing from macOS.",
        "ntfs.preflight.recovery_failed": "An earlier journal recovery did not complete cleanly. Write access stays disabled to protect your files; check the drive in Windows.",
        "ntfs.prune_undo.summary": "Removed %d old recovery backup(s); kept %d.",
        "rescue.error.no_space": "Not enough free space on the destination drive.",
        "rescue.error.symlink_special": "%@ (symbolic link or special file)",
        "help.shortcuts.drop": "Drag and drop any external drive or folder onto the menu bar icon, Dock icon, or main window to eject it safely.",
        "help.shortcuts.eject": "Eject selected drive (⌘E) · Eject all drives (⌘⇧E)",
        "help.shortcuts.nav": "Select previous or next drive (↑ / ↓, ⌘1–⌘9)",
        "help.shortcuts.open": "Open selected drive in Finder (⌘O or Return) · Terminal (⌘T)",
        "help.shortcuts.subtitle": "Navigate drives, open in Finder or Terminal, and safely eject from anywhere in macOS.",
        "help.shortcuts.title": "Keyboard Shortcuts & Quick Actions",
        "help.shortcuts.tools": "Copy mount path (⌥⌘C) · Check & Repair (⌘I) · Refresh (⌘R)",
        "menu.copy_path_selected": "Copy Mount Path",
        "menu.drives": "Drives",
        "menu.eject_named": "Eject “%@”",
        "menu.eject_selected": "Eject Selected Drive",
        "menu.exclude_eject_all": "Exclude from Eject All",
        "menu.excluded_badge": "Pinned",
        "menu.inspect_selected": "Check & Repair…",
        "menu.open_named": "Open “%@”",
        "menu.open_selected": "Open Selected Drive",
        "menu.open_terminal_selected": "Open in Terminal",
        "menubar.drop_hint": "Drop a drive or folder here to safely eject",
        "menubar.tooltip_count": "MountBridge · %d external drive(s) mounted",
        "settings.choose_app": "Choose Application…",
        "settings.global_hotkey": "Global shortcut for Eject All",
        "settings.global_hotkey_hint": "Safely ejects all non-pinned external drives from any app without Accessibility permission.",
        "settings.global_hotkey_off": "Off",
        "settings.menubar_count": "Show mounted drive count in menu bar",
        "settings.menubar_count_hint": "Displays a compact badge next to the menu bar icon whenever external drives are mounted.",
        "ui.msg.all_excluded": "All connected drives are excluded from Eject All. Eject individual drives if needed.",
        "ui.msg.path_copied": "Mount path copied to clipboard.",
        "format_ui.confirm_placeholder": "Enter %@",
        "menubar.pill.clean_metadata": "Clean .DS_Store",
        "menubar.pill.eject_sleep": "Eject on Sleep",
        "settings.ejection.add_app": "Add App…",
        "settings.global_hotkey_conflict": "This shortcut is already used by another app or macOS. Choose a different shortcut.",
        "ui.menu.auto_eject_sleep": "Auto-Eject on Sleep",
        "ui.menu.clean_metadata": "Clean .DS_Store Before Ejecting",
        "ui.menu.export_diagnostics": "Export Diagnostics Report…",
        "ui.menu.file": "File",
        "ui.menu.services": "Services",
        "ui.menu.show_drive_count": "Show Drive Count in Menu Bar",
        "help.shortcuts.menubar": "Menu bar icon: Left-click for popover · Right-click for quick menu · ⌥-click to open MountBridge",
        "help.shortcuts.nav_short": "Select previous or next drive",
        "ui.access.not_responding": "No Response",
        "ui.ntfs.no_response": "macOS received no reply from this volume. Pause transfers and save open documents to your Mac.",
        "ui.ntfs.unmount": "Unmount volume",
        "ui.button.refresh": "Refresh",
        "ui.button.copy_path": "Copy Path",
        "ui.msg.ntfs_setup_cancelled": "NTFS service setup was cancelled.",
        "ui.status.ntfs_ready_fskit": "NTFS: Ready · FSKit Module",
        "blocker.proc_term": "Requested stop for %@ (PID %d).",
        "blocker.proc_force_stop": "Force-stopped %@ (PID %d).",
        "blocker.stop.none_eligible": "No stoppable user processes remain on this drive.",
        "eject.blocker.badge.writing": "Writing",
        "eject.blocker.badge.folder": "Folder open",
        "eject.blocker.badge.reading": "Reading",
        "eject.blocker.badge.system": "macOS System",
        "eject.blocker.badge.protected": "Protected",
        "eject.blocker.hint.finder": "Close Finder windows showing this drive to release it.",
        "eject.blocker.hint.spotlight": "macOS indexing (Spotlight) is using this drive. Waiting for it to finish safely…",
        "eject.blocker.stopping": "Stopping selected processes and retrying safe ejection…",
        "eject.blocker.more_count": "+%d more",
        "eject.force_stop.title": "Force-stop blocking processes and eject safely?",
        "eject.force_stop.body": "Unsaved changes in these apps may be lost. Afterward, MountBridge flushes all disk buffers and ejects normally without force-unmounting.",
        "eject.force_stop.writing_warn": "Warning: %@ is actively writing to the drive. Force-stopping may leave an incomplete file.",
        "maintenance.progress.stopping": "Stopping verification…",
        "maintenance.outcome.cancelled.title": "Verification stopped",
        "maintenance.outcome.cancelled.detail": "File system verification was stopped before completion. Your drive was not modified.",
        "maintenance.outcome.cancelled.rec": "You can run file system verification again anytime.",
        "maintenance_ui.stop_verify": "Stop Verification",
        "maintenance_ui.verifying_hint": "Read-only verification may take several minutes on large drives and can be safely stopped anytime.",
        "maintenance_ui.repairing_hint": "Repair may take several minutes. Do not unplug the drive until macOS finishes.",
        "ntfs.journal.paused": "NTFS journal cleanup did not finish yet (%@). Select “Enable Write” to continue.",
        "ntfs.journal.paused_generic": "NTFS journal cleanup did not finish yet. Select “Enable Write” to continue.",
        "ntfs.replay.in_progress": "Replaying pending Windows NTFS journal… (%ds)",
        "settings.ejection.force_stop_note": "If an app does not release the drive, you can use “Force Stop & Eject…” directly on the ejection card. MountBridge never force-unmounts a drive and always flushes disk buffers cleanly.",
        "ui.button.cancel": "Cancel",
        "ui.button.quit_and_eject": "Quit & Eject",
        "ui.button.force_stop_eject": "Force Stop & Eject…",
        "ui.button.force_stop_confirm": "Force Stop & Eject"
    ]

    // Built-in Russian fallback table ensures standalone CLI tests and MountBridgeHelper
    // also render clean Russian whenever overrideLanguage == .ru (or system locale is Russian).
    private static let builtinRussianStrings: [String: String] = [
        "lang.system": "Системный",
        "volume.no_data_partitions": "Нет разделов с данными",
        "volume.linux_driver_needed": "Linux · требуется драйвер",
        "volume.format_unrecognized": "Формат не распознан",
        "access.locked": "Заблокирован",
        "access.unmounted": "Не подключён",
        "ntfs.legacy.conflict": "Для этого тома осталось подключение DiskPilot. Закройте файлы и безопасно извлеките диск в DiskPilot. Если DiskPilot уже удалён, сохраните работу и перезагрузите Mac. Затем обновите список дисков.",
        "access.checking": "Проверка доступа",
        "access.read_only": "Только чтение",
        "access.read_write": "Чтение и запись",
        "core.inventory.timeout": "macOS не ответила на запрос списка дисков. Обновите список и повторите попытку.",
        "core.inventory.partial_notice": "macOS ещё определяет часть дисков. Тома APFS и сложные разделы появятся после завершения проверки.",
        "core.explain.timeout": "Превышено время ожидания ответа от macOS. Операция могла продолжиться в фоновом режиме. Обновите список и пока не отключайте диск.",
        "core.explain.busy": "Диск занят. Дождитесь завершения копирования, закройте файлы и приложения, использующие диск, и повторите попытку. Принудительное отключение не выполнялось.\n%@",
        "core.explain.ntfs_dirty": "Том NTFS не был корректно отключён в Windows или содержит ошибки файловой системы, поэтому запись заблокирована. Полностью выключите Windows; если ошибки сохраняются, сохраните важные данные и проверьте диск в Windows.\n%@",
        "core.explain.failed_code": "Операция не выполнена (код %d). Обновите список дисков.",
        "core.da.unavailable": "Устройство недоступно",
        "core.da.unconfirmed": "macOS ещё не подтвердила отключение",
        "helper.service.enabled": "Включена",
        "helper.service.requires_approval": "Требуется разрешение в Системных настройках",
        "helper.service.not_registered": "Не установлена",
        "helper.service.not_found": "Описание службы не найдено",
        "helper.connect.socket_failed": "Не удалось подключиться к службе NTFS.",
        "helper.connect.not_started": "Служба NTFS не запущена. Откройте мастер настройки NTFS для установки.",
        "helper.connect.peer_unverified": "NTFS: не удалось подтвердить подлинность фоновой службы.",
        "helper.connect.no_reply": "Нет ответа от службы NTFS. Состояние операции неизвестно; обновите список и пока не отключайте диск.",
        "ntfs.service.busy": "Служба NTFS выполняет операцию с диском…",
        "ntfs.service.update_required": "Установлена устаревшая версия службы NTFS (требуется v%d). Обновите службу NTFS для продолжения работы.",
        "ntfs.service.setup_required": "NTFS: требуется настройка службы",
        "ntfs.status.local_ready": "NTFS: драйвер записи готов; доступ проверяется для каждого тома.",
        "ntfs.status.fuset_missing": "Драйвер записи NTFS не настроен. Включите расширение MountBridge FSKit (macOS 15.4 или новее) либо установите FUSE-T.",
        "ntfs.status.fskit_ready": "NTFS: расширение MountBridge FSKit встроено; включите его в «Системные настройки → Основные → Объекты входа и расширения → Расширения файловой системы».",
        "ntfs.status.missing_components": "Отсутствуют компоненты записи NTFS.",
        "ntfs.prune_undo.ok": "Старые резервные копии восстановления удалены.",
        "ntfs.cache.safe": "Надёжный (строгая запись)",
        "ntfs.cache.fast": "Быстрый (кэш отложенной записи)",
        "ntfs.backend.unavailable": "Запись на NTFS временно недоступна: macOS не удалось запустить драйвер записи NTFS. При наличии используется встроенный режим чтения. Повторные попытки приостановлены до обновления macOS или драйвера либо перезагрузки Mac.",
        "ntfs.permission.denied": "macOS запретила службе MountBridge NTFS доступ к диску. Включите «Полный доступ к диску» для MountBridge NTFS в разделе «Системные настройки → Конфиденциальность и безопасность → Полный доступ к диску». Затем обновите список дисков в MountBridge и выберите «Включить запись».",
        "ntfs.driver.already_running": "Для этого тома уже выполняется операция NTFS. Обновите список.",
        "ntfs.driver.mounted_rw": "Том NTFS подключён для чтения и записи.",
        "ntfs.driver.mounted_ro": "Том NTFS подключён только для чтения.",
        "ntfs.driver.mount_failed": "Не удалось подключить том NTFS. %@",
        "ntfs.driver.unconfirmed": "Состояние подключения NTFS ещё не подтверждено. Обновите список и пока не отключайте диск.",
        "ntfs.driver.timeout": "macOS не подтвердила подключение тома NTFS. %@",
        "ntfs.driver.launch_failed": "Не удалось запустить драйвер NTFS: %@",
        "ntfs.driver.fskit_error": "macOS не удалось запустить расширение файловой системы. Проверьте его разрешение в Системных настройках; если оно уже включено, сохраните работу и перезагрузите Mac.\n%@",
        "ntfs.mount.invalid_target": "NTFS: диск изменился или не подходит для записи.",
        "ntfs.mount.already_rw": "Том NTFS уже подключён для чтения и записи.",
        "ntfs.mount.no_token": "Не удалось подтвердить идентификатор подключения NTFS.",
        "ntfs.mount.driver_running": "%@\nДрайвер NTFS ещё работает; повторное подключение приостановлено.",
        "ntfs.mount.device_changed": "%@\nДиск изменился; восстановление остановлено.",
        "ntfs.mount.current_access": "%@\nТекущий доступ: %@.",
        "ntfs.mount.ro_fallback_ok": "%@\nДиск подключён только для чтения; файлы можно скопировать на Mac.",
        "ntfs.mount.ro_unconfirmed": "%@\nРежим чтения не подтверждён; повторное подключение приостановлено.",
        "ntfs.mount.ro_failed": "%@\nПодключение только для чтения: %@",
        "ntfs.mount.prepare_local_failed": "%@\nНе удалось подготовить папку подключения.",
        "ntfs.mount.register_unconfirmed": "Том подключён, но состояние диска не подтверждено. Пока не отключайте диск.",
        "ntfs.mount.ro_helper_ok": "%@\nТом NTFS подключён только для чтения через драйвер MountBridge.",
        "ntfs.mount.ro_both_failed": "%@\nСистемный режим чтения: %@\nДрайвер MountBridge: %@",
        "ntfs.mount.request_in_progress": "Запрос NTFS ещё выполняется. Обновите список.",
        "ntfs.mount.path_busy": "Предыдущее подключение NTFS ещё занято. Закройте его файлы и окна, обновите список дисков и повторите попытку.",
        "ntfs.mount.preflight_blocked": "Запись на NTFS заблокирована проверкой безопасности. %@",
        "ntfs.mount.changed_during_check": "Диск изменился во время проверки безопасности NTFS.",
        "ntfs.mount.changed_before_mount": "Состояние диска изменилось перед подключением NTFS.",
        "ntfs.mount.prepare_failed": "Не удалось подготовить папку подключения NTFS.",
        "ntfs.journal.progress": "Очистка журнала NTFS продолжается. Операция продолжится автоматически…",
        "ntfs.journal.progress_detail": "Очистка журнала NTFS продолжается. %@",
        "ntfs.handle.invalid_action": "Недопустимая команда службы NTFS.",
        "ntfs.handle.not_external": "NTFS: выбранный том не относится к поддерживаемому внешнему физическому диску.",
        "ntfs.unmount.no_receipt": "Не удалось подтвердить активное подключение NTFS для этого диска.",
        "ntfs.unmount.other_volume": "В точке подключения обнаружен другой том.",
        "ntfs.unmount.ok": "Том NTFS отключён.",
        "ntfs.unmount.draining": "Драйвер NTFS ещё завершает работу. Пока не отключайте диск.",
        "ntfs.journal.note.replay": "Windows не завершила работу с этим диском корректно. MountBridge применил незавершённые изменения журнала NTFS (обновлено блоков: %lld) и проверил том. Сохранена резервная копия для отката.",
        "ntfs.journal.note.clear": "Журнал NTFS был повреждён и не содержал незавершённых данных Windows. MountBridge очистил его автоматически; ваши файлы не изменялись.",
        "ntfs.handoff.unmount_failed": "Не удалось освободить системное подключение NTFS. %@",
        "ntfs.handoff.device_changed": "Диск изменился после отключения; подключение NTFS для записи не запускалось.",
        "ntfs.handoff.unmount_unconfirmed": "macOS ещё не подтвердила отключение тома. Повторное подключение приостановлено; пока не отключайте диск.",
        "format.kind.ntfs.subtitle": "Windows и Mac (через MountBridge) · файлы любого размера · оптимально для дисков Windows",
        "format.kind.exfat.subtitle": "Windows и Mac без дополнительных драйверов · файлы любого размера",
        "format.kind.apfs.subtitle": "Только для Mac (SSD и USB-накопители) · максимальная скорость и снимки",
        "format.kind.jhfs.subtitle": "Совместимость со старыми Mac и Time Machine",
        "format.kind.fat32.subtitle": "Старые ТВ, приставки и автомагнитолы · файлы до 4 ГБ",
        "format.hint.ntfs": "До 32 символов, без \\ / : * ? \" < > | и дефиса «-» в начале",
        "format.hint.exfat": "До 11 символов (ограничение exFAT), без \\ / : * ? \" < > | и дефиса «-» в начале",
        "format.hint.fat32": "До 11 латинских букв и цифр (A–Z, 0–9, пробел, - _), без дефиса «-» в начале",
        "format.hint.apple": "До 255 байт UTF-8, без : / и дефиса «-» в начале",
        "format.scheme.gpt.title": "GPT (рекомендуется)",
        "format.scheme.mbr.title": "MBR (старые ТВ · до 2 ТБ)",
        "format.scheme.gpt.subtitle": "Стандарт для Mac и Windows · поддержка дисков любого объёма",
        "format.scheme.mbr.subtitle": "Только для старых телевизоров и плееров · диски до 2 ТБ",
        "format.label.empty": "Введите имя тома.",
        "format.label.control_chars": "Имя тома не может содержать управляющие символы.",
        "format.label.no_leading_dash": "Имя тома не может начинаться с дефиса «-».",
        "format.label.ntfs_too_long": "Имя тома NTFS не может быть длиннее 32 символов.",
        "format.label.ntfs_forbidden": "Имя тома NTFS не может содержать символы \\ / : * ? \" < > |",
        "format.label.exfat_too_long": "Имя тома exFAT не может быть длиннее 11 символов.",
        "format.label.exfat_forbidden": "Имя тома exFAT не может содержать символы \\ / : * ? \" < > |",
        "format.label.fat32_too_long": "Имя тома FAT32 не может быть длиннее 11 символов.",
        "format.label.fat32_forbidden": "Для FAT32 допускаются только латинские буквы A–Z, цифры, пробел, - и _.",
        "format.label.apple_too_long": "Имя тома слишком длинное (максимум 255 байт UTF-8).",
        "format.label.apple_forbidden": "Имя тома не может содержать символы / и :.",
        "format.target.invalid_id": "Некорректный идентификатор физического диска.",
        "format.target.internal": "Внутренние диски защищены от форматирования.",
        "format.target.not_physical": "Форматирование доступно только для внешних физических дисков.",
        "format.target.startup": "Загрузочный диск защищён от форматирования.",
        "format.target.read_only": "Диск защищён от записи.",
        "format.target.invalid_size": "Не удалось подтвердить объём физического диска.",
        "format.target.system_partition": "На диске обнаружен системный раздел; форматирование запрещено.",
        "format.error.missing_tools": "Не найдены встроенные компоненты форматирования NTFS. Переустановите MountBridge.",
        "format.error.ack_required": "Требуется подтверждение удаления всех данных на диске.",
        "format.error.confirm_id": "Введите точный идентификатор диска (%@) для подтверждения.",
        "format.error.invalid_label": "Некорректное имя тома.",
        "format.error.scheme_unsupported": "Схема разделов %@ не поддерживается для выбранного формата или объёма диска.",
        "format.error.disk_missing": "Диск %@ больше не подключён. Операция остановлена.",
        "format.error.disk_changed": "Диск изменился после открытия окна форматирования. Закройте окно и выберите диск заново.",
        "format.progress.unmounting": "Безопасное отключение тома «%@» через службу NTFS…",
        "format.error.unmount_failed": "Не удалось безопасно отключить «%@» перед форматированием: %@",
        "format.error.changed_before_erase": "Состояние диска изменилось перед форматированием. Операция безопасно отменена.",
        "format.error.create_log": "Не удалось создать журнал форматирования.",
        "format.progress.ntfs_helper": "Форматирование %@ в NTFS («%@») через службу NTFS…",
        "format.progress.ntfs_admin": "Запрос прав администратора и форматирование %@ в NTFS («%@»)…",
        "format.progress.native": "Форматирование %@ в %@ («%@»)…",
        "format.result.cancelled": "Форматирование отменено. Диск не был изменён.",
        "format.result.fda_required": "macOS запретила прямой доступ к диску для форматирования в NTFS. Установите службу MountBridge NTFS и включите «Полный доступ к диску» для MountBridge NTFS (или MountBridge) в «Системные настройки → Конфиденциальность и безопасность → Полный доступ к диску», затем повторите попытку.",
        "format.result.fda_required_service": "macOS запретила службе MountBridge NTFS доступ к диску для форматирования. Откройте «Системные настройки → Конфиденциальность и безопасность → Полный доступ к диску», нажмите «+», выберите MountBridge NTFS.app (через Shift+Cmd+G или «Скопировать путь»), включите переключатель и повторите попытку.",
        "format.result.failed": "Форматирование не выполнено: %@",
        "format.result.unconfirmed_part": "Форматирование в NTFS завершилось без подтверждения нового раздела. Проверьте журнал и список дисков.",
        "format.result.ntfs_ok": "Диск «%@» (%@) отформатирован в NTFS (%@) и прошёл проверку безопасности.",
        "format.result.native_ok": "Диск «%@» (%@) отформатирован в %@ (%@).",
        "format.helper.invalid_args": "Некорректные параметры форматирования NTFS.",
        "format.helper.verify_failed": "Не удалось проверить физический диск перед форматированием в NTFS.",
        "format.helper.mkntfs_missing": "Компонент форматирования NTFS отсутствует или повреждён в службе NTFS. Переустановите службу NTFS.",
        "format.helper.preflight_missing": "Компонент проверки NTFS отсутствует или повреждён в службе NTFS. Переустановите службу NTFS.",
        "format.helper.partition_failed": "Не удалось подтвердить новый раздел данных после стирания диска.",
        "blocker.app_quit": "Запрошено завершение %@ (PID %d).",
        "blocker.disk_proc_term": "Отправлен запрос на завершение процесса, запущенного с диска (PID %d).",
        "blocker.app_fallback": "приложения",
        "eject.blockers.using": "Диск используют: %@.",
        "eject.blockers.holding": "Диск занят процессом %@ (PID %@).",
        "eject.blockers.generic": "macOS сообщает, что диск занят. Список активных процессов может быть недоступен.",
        "eject.cancelled": "Ожидание извлечения отменено. Перед отключением кабеля извлеките диск снова.",
        "eject.timeout_10m": "Не удалось извлечь диск за 10 минут. Закройте открытые файлы и повторите попытку. Пока не отключайте кабель.",
        "eject.absent": "Диск был отключён до завершения извлечения. Безопасное извлечение не подтверждено.",
        "eject.unavailable": "Не удалось проверить состояние диска. Извлечение остановлено; пока не отключайте кабель.",
        "eject.changed": "Состав разделов или идентификатор диска изменился. Извлечение остановлено; выберите диск заново.",
        "eject.progress.attempt": "Безопасное извлечение всех разделов · попытка %d…",
        "eject.progress.verifying": "Подтверждение безопасного извлечения…",
        "eject.ok.absent": "Диск извлечён. Теперь можно отключить кабель.",
        "eject.changed.after": "После извлечения обнаружен другой диск. Проверьте список дисков.",
        "eject.ok.unmounted": "macOS подтвердила извлечение, все тома отключены. Теперь можно отключить кабель.",
        "eject.uncertain.verify": "macOS приняла запрос, но подтвердить отключение не удалось. Пока не отключайте кабель.",
        "eject.uncertain.still_present": "macOS приняла запрос, но диск всё ещё виден в системе. Безопасное извлечение не подтверждено; пока не отключайте кабель.",
        "eject.progress.retry": "%@ %@ Повторные попытки выполняются автоматически (до 10 минут). Если приложение просит сохранить файлы, ответьте в его окне.",
        "eject.ntfs.cancelled": "Извлечение отменено.",
        "eject.reverify_failed": "Не удалось повторно проверить состояние диска.",
        "eject.stopped": "Ожидание извлечения остановлено; пока не отключайте кабель.",
        "maintenance.smart.failing.title": "Диск сообщает об аппаратной неисправности",
        "maintenance.smart.failing.detail": "S.M.A.R.T.: %@. Программное исправление не устраняет аппаратные повреждения.",
        "maintenance.smart.failing.rec": "В первую очередь сохраните важные данные. При щелчках, самопроизвольных отключениях или ошибках чтения прекратите работу с диском и обратитесь в центр восстановления данных.",
        "ui.button.drive_diagnostics": "Диагностика…",
        "maintenance_ui.drive_diagnostics": "Диагностика диска",
        "maintenance.legacy.title": "Старое подключение DiskPilot мешает работе с томом",
        "maintenance.legacy.detail": "Обнаружен конфликт подключений. Ошибки NTFS не подтверждены.",
        "maintenance.legacy.rec": "Закройте файлы и безопасно извлеките диск в DiskPilot. Если DiskPilot уже удалён, сохраните работу и перезагрузите Mac. Затем обновите список дисков.",
        "maintenance.locked.title": "Том заблокирован",
        "maintenance.locked.detail": "Сначала требуется пароль или ключ восстановления.",
        "maintenance.locked.rec": "Разблокируйте том в Дисковой утилите. MountBridge никогда не сохраняет ваш пароль.",
        "maintenance.smart.verified": "S.M.A.R.T. не сообщает о сбое, но это не исключает возможных аппаратных дефектов.",
        "maintenance.smart.unavailable": "S.M.A.R.T. недоступен: состояние оборудования не определено.",
        "maintenance.unpartitioned.model_fallback": "внешний диск",
        "maintenance.unpartitioned.title": "На диске нет разделов с данными",
        "maintenance.unpartitioned.detail": "Физический диск %@ (%@). %@",
        "maintenance.unpartitioned.rec": "Если на диске были важные данные, не форматируйте его — сначала воспользуйтесь инструментами восстановления. Для нового или пустого диска выберите «Форматировать…» в MountBridge.",
        "maintenance.ntfs.scheme": "схема %@",
        "maintenance.ntfs.bridge": "Запись на NTFS через MountBridge активна",
        "maintenance.ntfs.title": "NTFS: проверка и исправление файловой системы в Windows",
        "maintenance.ntfs.rec": "MountBridge автоматически применяет незавершённый журнал Windows (сохраняя резервную копию для отката) и очищает пустой повреждённый журнал. Если требуется chkdsk, активна гибернация или есть ошибки структуры, сохраните доступные файлы и проверьте диск в Windows.",
        "maintenance.unsupported.title": "Для этого формата нужен другой инструмент",
        "maintenance.unsupported.detail": "Формат: %@. %@",
        "maintenance.unsupported.rec": "Для раздела Linux используйте Linux и его штатные средства проверки файловой системы. Если файлы пропали, сначала работайте с образом диска.",
        "maintenance.overview.title": "Экспресс-проверка завершена",
        "maintenance.overview.detail": "%@ · %@. %@",
        "maintenance.overview.last_event": "\nПоследнее событие: %@",
        "maintenance.overview.rec": "Структура файловой системы и поверхность диска ещё не проверялись. Если файлы открываются, сначала сохраните важные данные, а затем запустите проверку файловой системы.",
        "maintenance.error.create_log": "Не удалось создать отчёт об операции.",
        "maintenance.progress.running": "Выполняется операция…",
        "maintenance.outcome.timeout.title": "Исход операции неизвестен",
        "maintenance.outcome.timeout.rec": "Не отключайте диск. Дождитесь завершения системной операции и обновите список.",
        "maintenance.outcome.io.title": "Обнаружены ошибки ввода-вывода",
        "maintenance.outcome.io.rec": "В первую очередь сохраните важные данные. Причиной может быть неисправный диск, кабель или питание. Если ошибки повторяются, прекратите чтение; автоматическое исправление отключено.",
        "maintenance.outcome.repaired.title": "Исправление завершено, повторная проверка пройдена",
        "maintenance.outcome.verified.title": "Проверка файловой системы пройдена",
        "maintenance.outcome.ok.detail": "macOS завершила проверку без ошибок. Эта проверка не тестирует каждый отдельный файл и всю поверхность диска.",
        "maintenance.outcome.ok.rec": "Откройте важные файлы, чтобы убедиться в их сохранности, и поддерживайте актуальную резервную копию.",
        "maintenance.outcome.blocked.title": "Проверка или исправление не выполнены",
        "maintenance.outcome.blocked.rec": "Закройте открытые файлы на диске. Если macOS запрашивает права владельца или администратора, воспользуйтесь Дисковой утилитой. Автоматический повтор исправления не выполняется.",
        "maintenance.outcome.damaged.title": "Проверка обнаружила ошибки структуры",
        "maintenance.outcome.damaged.detail": "macOS обнаружила повреждение файловой системы. Подробности сохранены в отчёте проверки.",
        "maintenance.outcome.damaged.rec": "Сначала сохраните доступные файлы на другой диск. Затем можно запустить исправление файловой системы.",
        "maintenance.outcome.ownership.rec": "Если macOS запрашивает права владельца или администратора, воспользуйтесь Дисковой утилитой.",
        "maintenance.outcome.uncertain.title": "Успешное завершение не подтверждено",
        "maintenance.outcome.uncertain.rec": "Просмотрите отчёт. Сохраните важные данные и откройте Дисковую утилиту для дальнейшей диагностики.",
        "maintenance.blocked.title": "Операция не запущена",
        "maintenance.blocked.rec": "Обновите список и выберите диск заново.",
        "maintenance.blocked.ineligible": "Диск изменился, заблокирован или не поддерживает этот вид проверки.",
        "maintenance.blocked.approval": "Для исправления требуется актуальный результат проверки и подтверждение риска потери данных.",
        "maintenance.blocked.no_info": "Не удалось проверить состояние диска.",
        "maintenance.blocked.read_only": "Диск защищён от записи или режим записи не подтверждён. Исправление не запущено.",
        "maintenance.blocked.changed_or_log": "Диск изменился или не удалось создать отчёт.",
        "maintenance.progress.repairing": "macOS исправляет файловую систему. Не отключайте диск до завершения операции.",
        "maintenance.progress.verifying": "macOS проверяет файловую систему. Доступ к файлам может временно прерваться.",
        "maintenance.changed_after.title": "Диск изменился после операции",
        "maintenance.changed_after.rec": "Безопасное состояние не подтверждено. Обновите список дисков.",
        "maintenance.after_repair_log.title": "Не удалось создать отчёт повторной проверки",
        "maintenance.progress.reverify": "Исправление завершено. Выполняется независимая повторная проверка…",
        "maintenance.after_repair_changed.title": "Диск изменился; результат не подтверждён",
        "rescue.rejected.selection": "Выберите доступные файлы на этом томе и папку назначения на Mac или другом физическом диске. Копирование не началось.",
        "rescue.rejected.cancelled": "Копирование отменено до начала.",
        "rescue.rejected.mkdir": "Не удалось создать папку назначения: %@",
        "rescue.stopped.changed": "Диск или путь назначения изменился. Копирование оставшихся файлов остановлено.",
        "rescue.error.item_mkdir": "Не удалось создать папку для объекта %d.",
        "rescue.progress.item": "Сохранение объекта %d из %d: %@. Исходный диск не изменяется.",
        "rescue.stopped.partial": "Текущий объект мог быть скопирован частично.",
        "rescue.error.item_unconfirmed": "Объект %d не подтверждён: %@",
        "rescue.summary.base": "Скопировано выбранных объектов: %d из %d. Ошибок: %d.",
        "rescue.summary.cancelled_suffix": " Копирование остановлено; частично скопированные файлы сохранены.",
        "rescue.summary.disclaimer": "\nЭто копия доступных файлов. Удалённые файлы и нечитаемые секторы не восстановлены; побайтовое сравнение не выполнялось.",
        "rescue.error.write_report": "Не удалось записать итоговый отчёт: %@",
        "recovery.ineligible": "Диск изменился, заблокирован или требует отдельного драйвера. Подключение остановлено.",
        "recovery.mounted_status": "«%@»: %@.",
        "recovery.access_unconfirmed": "Режим доступа ещё не подтверждён.",
        "recovery.mount_unconfirmed": "macOS приняла запрос, но подключение и режим доступа не подтверждены. Повторное подключение приостановлено.",
        "recovery.ntfs_ro_suffix": " Запись на NTFS недоступна; файлы можно скопировать на Mac.",
        "recovery.ro_fallback": "Том «%@» подключён только для чтения, так как обычное подключение не удалось. Сохраните важные данные.",
        "recovery.ro_fallback_failed": "%@\nПодключение только для чтения: %@",
        "ntfs.status.oss_ro_only": "NTFS доступна только для чтения. Обновите службу NTFS в мастере настройки, чтобы установить встроенный драйвер записи.",
        "ntfs.status.oss_fuset_no_driver": "На этом Mac установлен FUSE-T. Для записи на NTFS включите расширение MountBridge FSKit на macOS 15.4 или новее либо настройте локальную конфигурацию с FUSE-T.",
        "ntfs.status.oss_fuset_no_driver_fskit": "Включите расширение MountBridge FSKit в «Системные настройки → Основные → Объекты входа и расширения → Расширения файловой системы».",
        "format.helper.devid_required": "Для форматирования диска в NTFS требуется пароль администратора.",
        "format.helper.auth_invalid": "Подтверждение администратора истекло или не соответствует выбранному диску. Повторите попытку.",
        "core.da.busy": "Диск занят. %@",
        "core.da.error": "Системная ошибка диска (%d): %@",
        "eject.progress.cleaning_metadata": "Удаление служебных файлов macOS…",
        "maintenance.smart.status.failed": "Неисправен",
        "maintenance.smart.status.failing": "Критический (сбой)",
        "maintenance.smart.status.unsupported": "Не поддерживается",
        "ntfs.preflight.busy": "Том сейчас занят или недоступен для проверки. Закройте приложения, использующие диск, и повторите попытку.",
        "ntfs.preflight.dirty": "Windows пометила этот том NTFS для проверки. Подключите диск к Windows, выполните проверку диска (chkdsk) и безопасно извлеките его.",
        "ntfs.preflight.fast_startup": "Функция «Быстрый запуск» Windows оставила том заблокированным для записи. Перезагрузите Windows или отключите быстрый запуск и полностью выключите компьютер.",
        "ntfs.preflight.hibernated": "Том содержит состояние гибернации Windows. Загрузите Windows, полностью выключите компьютер и снова подключите диск.",
        "ntfs.preflight.pending_log": "На томе NTFS есть незавершённые изменения журнала Windows. Подключите диск к Windows и полностью выключите систему перед записью на macOS.",
        "ntfs.preflight.recovery_failed": "Предыдущее восстановление журнала завершилось с ошибкой. Запись заблокирована для защиты данных — проверьте диск в Windows.",
        "ntfs.prune_undo.summary": "Удалено старых резервных копий: %d, сохранено: %d.",
        "rescue.error.no_space": "Недостаточно свободного места на диске назначения.",
        "rescue.error.symlink_special": "%@ (символическая ссылка или специальный файл)",
        "help.shortcuts.drop": "Перетащите любой внешний диск или папку на иконку в строке меню, в Dock или в окно программы для безопасного извлечения.",
        "help.shortcuts.eject": "Извлечь выбранный диск (⌘E) · Извлечь все диски (⌘⇧E)",
        "help.shortcuts.nav": "Выбрать предыдущий или следующий диск (↑ / ↓, ⌘1–⌘9)",
        "help.shortcuts.open": "Открыть выбранный диск в Finder (⌘O или Return) · в Терминале (⌘T)",
        "help.shortcuts.subtitle": "Переключайтесь между дисками, открывайте их в Finder или Терминале и безопасно извлекайте из любой точки macOS.",
        "help.shortcuts.title": "Сочетания клавиш и быстрые действия",
        "help.shortcuts.tools": "Копировать путь (⌥⌘C) · Проверка и исправление (⌘I) · Обновить (⌘R)",
        "menu.copy_path_selected": "Копировать путь подключения",
        "menu.drives": "Диски",
        "menu.eject_named": "Извлечь «%@»",
        "menu.eject_selected": "Извлечь выбранный диск",
        "menu.exclude_eject_all": "Исключить из «Извлечь все»",
        "menu.excluded_badge": "Закреплён",
        "menu.inspect_selected": "Проверка и исправление…",
        "menu.open_named": "Открыть «%@»",
        "menu.open_selected": "Открыть выбранный диск",
        "menu.open_terminal_selected": "Открыть в Терминале",
        "menubar.drop_hint": "Перетащите диск или папку сюда для безопасного извлечения",
        "menubar.tooltip_count": "MountBridge · подключено внешних дисков: %d",
        "settings.choose_app": "Выбрать программу…",
        "settings.global_hotkey": "Глобальное сочетание для «Извлечь все»",
        "settings.global_hotkey_hint": "Безопасно извлекает все незакреплённые внешние диски из любого приложения без прав универсального доступа.",
        "settings.global_hotkey_off": "Выкл.",
        "settings.menubar_count": "Показывать число дисков в строке меню",
        "settings.menubar_count_hint": "Отображает компактное число рядом с иконкой в строке меню, когда подключены внешние диски.",
        "ui.msg.all_excluded": "Все подключённые диски исключены из «Извлечь все». Извлеките нужный диск отдельно.",
        "ui.msg.path_copied": "Путь подключения скопирован в буфер обмена.",
        "format_ui.confirm_placeholder": "Введите %@",
        "menubar.pill.clean_metadata": "Очищать .DS_Store",
        "menubar.pill.eject_sleep": "Извлекать при сне",
        "settings.ejection.add_app": "Добавить программу…",
        "settings.global_hotkey_conflict": "Это сочетание уже занято другим приложением или macOS. Выберите другое сочетание.",
        "ui.menu.auto_eject_sleep": "Автоизвлечение при сне",
        "ui.menu.clean_metadata": "Очищать .DS_Store перед извлечением",
        "ui.menu.export_diagnostics": "Экспортировать отчёт диагностики…",
        "ui.menu.file": "Файл",
        "ui.menu.services": "Службы",
        "ui.menu.show_drive_count": "Показывать число дисков в строке меню",
        "help.shortcuts.menubar": "Иконка в строке меню: левый клик — поповер · правый — быстрое меню · ⌥-клик — открыть MountBridge",
        "help.shortcuts.nav_short": "Выбрать предыдущий или следующий диск",
        "ui.access.not_responding": "Нет ответа",
        "ui.ntfs.no_response": "macOS не получила ответа от этого тома. Приостановите копирование и сохраните открытые документы на Mac.",
        "ui.ntfs.unmount": "Отключить том",
        "ui.button.refresh": "Обновить",
        "ui.button.copy_path": "Скопировать путь",
        "ui.msg.ntfs_setup_cancelled": "Настройка службы NTFS отменена.",
        "ui.status.ntfs_ready_fskit": "NTFS: готов · модуль FSKit",
        "blocker.proc_term": "Запрошено завершение %@ (PID %d).",
        "blocker.proc_force_stop": "Принудительно остановлен процесс %@ (PID %d).",
        "blocker.stop.none_eligible": "Нет пользовательских процессов, которые можно остановить.",
        "eject.blocker.badge.writing": "Запись",
        "eject.blocker.badge.folder": "Открыта папка",
        "eject.blocker.badge.reading": "Чтение",
        "eject.blocker.badge.system": "Система macOS",
        "eject.blocker.badge.protected": "Защищено",
        "eject.blocker.hint.finder": "Закройте окна Finder с этим диском, чтобы освободить его.",
        "eject.blocker.hint.spotlight": "Индексация macOS (Spotlight) использует этот диск. Ожидаем безопасного завершения…",
        "eject.blocker.stopping": "Останавливаем выбранные процессы и повторяем безопасное извлечение…",
        "eject.blocker.more_count": "и ещё %d",
        "eject.force_stop.title": "Принудительно остановить процессы и безопасно извлечь?",
        "eject.force_stop.body": "Несохранённые данные в этих программах могут быть потеряны. После остановки MountBridge полностью сбросит кэш диска и выполнит обычное безопасное извлечение (без принудительного отключения тома).",
        "eject.force_stop.writing_warn": "Внимание: %@ сейчас записывает данные на диск. Принудительная остановка может оставить недописанный файл.",
        "maintenance.progress.stopping": "Остановка проверки…",
        "maintenance.outcome.cancelled.title": "Проверка остановлена",
        "maintenance.outcome.cancelled.detail": "Проверка файловой системы остановлена до завершения. Данные на диске не изменялись.",
        "maintenance.outcome.cancelled.rec": "Вы можете запустить проверку файловой системы снова в любое время.",
        "maintenance_ui.stop_verify": "Остановить проверку",
        "maintenance_ui.verifying_hint": "Проверка без записи может занять несколько минут на больших дисках; её можно безопасно остановить в любой момент.",
        "maintenance_ui.repairing_hint": "Исправление может занять несколько минут. Не отключайте диск до завершения работы macOS.",
        "ntfs.journal.paused": "Очистка журнала NTFS ещё не завершилась (%@). Нажмите «Включить запись», чтобы продолжить.",
        "ntfs.journal.paused_generic": "Очистка журнала NTFS ещё не завершилась. Нажмите «Включить запись», чтобы продолжить.",
        "ntfs.replay.in_progress": "Применение незавершённого журнала NTFS Windows… (%d с)",
        "settings.ejection.force_stop_note": "Если программа не освобождает диск, можно воспользоваться кнопкой «Остановить принудительно…» прямо на карточке извлечения. MountBridge никогда не делает принудительное отключение тома и всегда полностью сбрасывает кэш диска.",
        "ui.button.cancel": "Отмена",
        "ui.button.quit_and_eject": "Закрыть и извлечь",
        "ui.button.force_stop_eject": "Остановить принудительно…",
        "ui.button.force_stop_confirm": "Остановить и извлечь"
    ]
}

func L(_ key: String, _ fallback: String, _ args: CVarArg...) -> String {
    L10n.tr(key, fallback: fallback, arguments: args)
}
