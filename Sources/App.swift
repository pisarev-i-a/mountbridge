// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import DiskArbitration
import ServiceManagement
import Combine
import UserNotifications
import Carbon.HIToolbox
import UniformTypeIdentifiers

// MARK: - Notifications (Safe Outside .app Bundle)

enum NotificationManager {
    static var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    static func requestAuthorizationIfNeeded() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func send(id: String, title: String, body: String) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

// MARK: - Preferred Terminal Detection

struct TerminalAppChoice: Identifiable, Hashable {
    var id: String
    var name: String
    var url: URL?
}

enum PreferredTerminal {
    static let userDefaultsKey = "preferredTerminalBundleID"
    static let autoValue = "auto"
    static let fallbackTerminalPath = "/System/Applications/Utilities/Terminal.app"

    static var knownTerminals: [(bundleID: String, name: String)] {
        [
            ("com.mitchellh.ghostty", "Ghostty"),
            ("dev.warp.Warp-Stable", "Warp"),
            ("com.googlecode.iterm2", "iTerm2"),
            ("com.github.wez.wezterm", "WezTerm"),
            ("net.kovidgoyal.kitty", "Kitty"),
            ("org.alacritty", "Alacritty"),
            ("com.apple.Terminal", localizedDefaultTerminalName()),
        ]
    }

    static func localizedDefaultTerminalName(at path: String = fallbackTerminalPath) -> String {
        if L10n.overrideLanguage == .system,
           L10n.resolvedLanguageCode == L10n.resolveSystemLanguageCode(),
           FileManager.default.fileExists(atPath: path) {
            let display = FileManager.default.displayName(atPath: path)
            let stripped = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
            if !stripped.isEmpty {
                return stripped
            }
        }
        return L("settings.terminal.default_name", "Terminal")
    }

    static func displayName(for choice: TerminalAppChoice) -> String {
        if choice.id == "com.apple.Terminal" {
            return localizedDefaultTerminalName(at: choice.url?.path ?? fallbackTerminalPath)
        }
        return choice.name
    }

    static func installedTerminals() -> [TerminalAppChoice] {
        var result: [TerminalAppChoice] = []
        for entry in knownTerminals {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.bundleID) {
                let name = entry.bundleID == "com.apple.Terminal"
                    ? localizedDefaultTerminalName(at: url.path)
                    : entry.name
                result.append(TerminalAppChoice(id: entry.bundleID, name: name, url: url))
            }
        }
        if !result.contains(where: { $0.id == "com.apple.Terminal" }) {
            let fallbackURL = URL(fileURLWithPath: fallbackTerminalPath)
            if FileManager.default.fileExists(atPath: fallbackURL.path) {
                result.append(
                    TerminalAppChoice(
                        id: "com.apple.Terminal",
                        name: localizedDefaultTerminalName(at: fallbackURL.path),
                        url: fallbackURL
                    )
                )
            }
        }
        return result
    }

    static func autoDetectedTerminal() -> TerminalAppChoice {
        if let first = installedTerminals().first {
            return first
        }
        return TerminalAppChoice(
            id: "com.apple.Terminal",
            name: localizedDefaultTerminalName(),
            url: URL(fileURLWithPath: fallbackTerminalPath)
        )
    }

    static func resolveURL(for bundleID: String) -> URL {
        let cleaned = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty && cleaned != autoValue,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: cleaned) {
            return url
        }
        if cleaned.isEmpty || cleaned == autoValue,
           let detected = autoDetectedTerminal().url {
            return detected
        }
        return URL(fileURLWithPath: fallbackTerminalPath)
    }
}

// MARK: - Global Hotkey (Carbon RegisterEventHotKey — Zero Accessibility Prompt)

enum GlobalHotKeyPreset: String, CaseIterable, Identifiable {
    case off = "off"
    case ctrlOptCmdE = "ctrl_opt_cmd_e"
    case cmdOptShiftE = "cmd_opt_shift_e"
    case ctrlShiftE = "ctrl_shift_e"
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .off: return L("settings.global_hotkey_off", "Off")
        case .ctrlOptCmdE: return "⌃⌥⌘E"
        case .cmdOptShiftE: return "⌥⇧⌘E"
        case .ctrlShiftE: return "⌃⇧E"
        }
    }
}

final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()
    private static let signature: OSType = 0x4450_484B // 'MBHK'
    private static let hotKeyIDValue: UInt32 = 1

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var onTrigger: (() -> Void)?

    private init() {}

    static func carbonDescriptor(for preset: GlobalHotKeyPreset) -> (keyCode: UInt32, modifiers: UInt32)? {
        switch preset {
        case .off:
            return nil
        case .ctrlOptCmdE:
            return (UInt32(kVK_ANSI_E), UInt32(controlKey | optionKey | cmdKey))
        case .cmdOptShiftE:
            return (UInt32(kVK_ANSI_E), UInt32(cmdKey | optionKey | shiftKey))
        case .ctrlShiftE:
            return (UInt32(kVK_ANSI_E), UInt32(controlKey | shiftKey))
        }
    }

    @discardableResult
    func apply(preset: GlobalHotKeyPreset, onTrigger: @escaping () -> Void) -> Bool {
        self.onTrigger = onTrigger
        #if !UI_TEST
        unregisterCurrent()
        guard let descriptor = Self.carbonDescriptor(for: preset) else {
            return true
        }
        installHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: Self.hotKeyIDValue)
        let status = RegisterEventHotKey(
            descriptor.keyCode,
            descriptor.modifiers,
            id,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            hotKeyRef = ref
            return true
        }
        return false
        #else
        return true
        #endif
    }

    func unregister() {
        onTrigger = nil
        #if !UI_TEST
        unregisterCurrent()
        #endif
    }

    #if !UI_TEST
    private func unregisterCurrent() {
        if let ref = hotKeyRef {
            _ = UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard err == noErr,
                  hkID.signature == GlobalHotKeyManager.signature,
                  hkID.id == GlobalHotKeyManager.hotKeyIDValue else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                manager.onTrigger?()
            }
            return noErr
        }
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handler: EventHandlerRef?
        if InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, userData, &handler) == noErr {
            eventHandlerRef = handler
        }
    }
    #endif
}

// MARK: - View Models

struct EjectCard: Identifiable {
    var whole: String
    var name: String
    var message: String
    var running: Bool
    var warning: Bool
    var identity: String? = nil
    var blockers: [BlockingProcess] = []
    var mounts: [String] = []
    var stoppingBlockers: Bool = false
    var confirmingForceStop: Bool = false
    var stopStatusMessage: String? = nil
    var id: String { whole }
}

struct FormatSheetID: Identifiable {
    let id: String
}

struct DiskGroup: Identifiable {
    var whole: String
    var volumes: [Volume]
    var id: String { whole }
    var mediaName: String { volumes.first(where: { !$0.mediaName.isEmpty })?.mediaName ?? whole }
    var schemeLabel: String { volumes.first(where: { !$0.schemeLabel.isEmpty })?.schemeLabel ?? "" }
    var totalSize: Int64 { volumes.reduce(0) { $0 + max(0, $1.size) } }
}

final class Model: ObservableObject {
    @Published var volumes: [Volume] = []
    @Published var busyWholes: Set<String> = []
    @Published var globalBusy = false
    @Published var refreshing = false
    private var refreshInFlight = false
    private enum Feedback {
        case general, inventory, mount(String, expectsWrite: Bool), drive(identity: String?, whole: String)
    }
    private var feedback = Feedback.general
    private var feedbackRevision: UInt64 = 0
    @Published var message: String = L("ui.status.checking_drives", "Checking connected drives…") {
        didSet {
            feedbackRevision &+= 1
            feedback = .general
        }
    }
    @Published var warning = false
    @Published var ejections: [String: EjectCard] = [:]
    private var ejectTokens: [String: EjectCancellation] = [:]
    @Published var events: [String] = []
    @Published var languageVersion: Int = 0
    @Published var appLanguage: AppLanguage = L10n.overrideLanguage
    @Published var auto: Bool = UserDefaults.standard.object(forKey: "auto") as? Bool ?? false {
        didSet { UserDefaults.standard.set(auto, forKey: "auto") }
    }
    @Published var closeBlockers: Bool = UserDefaults.standard.bool(forKey: "closeBlockers") {
        didSet { UserDefaults.standard.set(closeBlockers, forKey: "closeBlockers") }
    }
    @Published var ejectOnSleep: Bool = UserDefaults.standard.bool(forKey: "ejectOnSleep") {
        didSet { UserDefaults.standard.set(ejectOnSleep, forKey: "ejectOnSleep") }
    }
    @Published var cleanJunkBeforeEject: Bool = cleanJunkBeforeEjectEnabled {
        didSet { cleanJunkBeforeEjectEnabled = cleanJunkBeforeEject }
    }
    @Published var ntfsCacheMode: NTFSCacheMode = NTFSCacheMode.preferred {
        didSet { NTFSCacheMode.preferred = ntfsCacheMode }
    }
    @Published var preferredTerminalBundleID: String =
        UserDefaults.standard.string(forKey: PreferredTerminal.userDefaultsKey) ?? PreferredTerminal.autoValue {
        didSet {
            UserDefaults.standard.set(preferredTerminalBundleID, forKey: PreferredTerminal.userDefaultsKey)
        }
    }
    @Published var globalEjectHotKey: GlobalHotKeyPreset =
        GlobalHotKeyPreset(rawValue: UserDefaults.standard.string(forKey: "globalEjectHotKey") ?? "") ?? .off {
        didSet {
            UserDefaults.standard.set(globalEjectHotKey.rawValue, forKey: "globalEjectHotKey")
            let registered = GlobalHotKeyManager.shared.apply(preset: globalEjectHotKey) { [weak self] in
                self?.ejectAll()
            }
            globalHotKeyConflict = !registered
        }
    }
    @Published var globalHotKeyConflict: Bool = false
    @Published var showMenuBarDriveCount: Bool = UserDefaults.standard.bool(forKey: "showMenuBarDriveCount") {
        didSet { UserDefaults.standard.set(showMenuBarDriveCount, forKey: "showMenuBarDriveCount") }
    }
    @Published var excludedFromEjectAllIDs: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "excludedFromEjectAllIDs") ?? []) {
        didSet { UserDefaults.standard.set(Array(excludedFromEjectAllIDs).sorted(), forKey: "excludedFromEjectAllIDs") }
    }
    @Published var selectedWhole: String? = nil
    @Published var protectedBundleIDs: [String] = Array(BlockerProtection.configuredBundleIDs()).sorted()
    @Published var recoveryNotes: [String: String] = [:]
    /// Write failures per volume identity; dropped once that volume is writable.
    var failedWriteNotes: [String: String] = [:]
    @Published var healthReports: [String: HealthReport] = [:]
    @Published var resolvedVolumeFS: [String: String] = [:]
    @Published var maintenanceActiveWholes = Set<String>()
    @Published var maintenanceProgressByWhole: [String: String] = [:]
    @Published var formattingRunning = false
    @Published var formatProgress = ""
    @Published var formatResult: FormatResult? = nil
    @Published var formattingWholes = Set<String>()
    @Published var maintenanceWholes = Set<String>()
    @Published var rescueResults: [String: RescueResult] = [:]
    var rescueTokensByWhole: [String: EjectCancellation] = [:]
    var verifyTokensByWhole: [String: EjectCancellation] = [:]
    @Published var ntfsPreferences = NTFSPreferences(
        saved: UserDefaults.standard.dictionary(forKey: NTFSPreferences.defaultsKey) as? [String: String] ?? [:]
    )
    private var deniedNTFS = Set<String>()
    var mountQueue = AutoMountQueue()
    var recoveryTimer: Timer?
    @Published var login: String = ""
    @Published var loginEnabled = false
    @Published var loginRequiresApproval = false
    @Published var ntfsReady = false
    @Published var ntfsConfigured = false
    @Published var ntfsOutdated = false
    @Published var ntfsPermissionRequired = false
    @Published var ntfsUpdateAvailable = false
    @Published var ntfsStatus: String = L("ui.status.checking_ntfs", "Checking NTFS service…")
    @Published var ntfsBackendKind: String = detectedNTFSBackendKind()
    @Published var guardLogExists = false
    @Published var usesLocalBridge = true

    private var sleepEjectedIdentities = Set<String>()
    private var sleepWasRWNTFS = Set<String>()
    private var sleepCancellation: EjectCancellation? = nil
    private var wakeWorkItem: DispatchWorkItem? = nil

    let worker = DispatchQueue(label: "io.github.mountbridge.work", qos: .utility)
    let diskOpQueue = DispatchQueue(label: "io.github.mountbridge.diskop", qos: .utility, attributes: .concurrent)
    var session: DASession?
    var debounce: DispatchWorkItem?
    /// Intentionally ejected volume identities for the current macOS boot session (not leaked across reboots).
    var suppressed = Set<String>()
    var pendingRefresh = false
    private var pendingManualRefresh = false
    @Published var initialized = false
    private let sleepLock = NSLock()
    private var _pausedForSleep = false
    var pausedForSleep: Bool {
        get {
            sleepLock.lock()
            defer { sleepLock.unlock() }
            return _pausedForSleep
        }
        set {
            sleepLock.lock()
            _pausedForSleep = newValue
            sleepLock.unlock()
        }
    }
    private let quittingLock = NSLock()
    private var _quitting = false
    var quitting: Bool {
        get {
            quittingLock.lock()
            defer { quittingLock.unlock() }
            return _quitting
        }
        set {
            quittingLock.lock()
            _quitting = newValue
            quittingLock.unlock()
        }
    }
    var windowVisible = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []

    /// Computed aggregate flags preserved for backward compatibility.
    var busy: Bool { globalBusy || !busyWholes.isEmpty }
    var maintenanceRunning: Bool { !maintenanceActiveWholes.isEmpty }
    var hasActiveEjections: Bool { !ejectTokens.isEmpty }
    var hasUninterruptibleOperation: Bool { formattingRunning || !maintenanceWholes.isEmpty }
    var excludedWholes: Set<String> {
        Set(ejectTokens.keys)
            .union(formattingWholes)
            .union(maintenanceWholes)
            .union(maintenanceActiveWholes)
            .union(busyWholes)
    }

    func isDiskBusy(_ whole: String) -> Bool {
        globalBusy
            || busyWholes.contains(whole)
            || isEjectingWhole(whole)
            || formattingWholes.contains(whole)
            || maintenanceWholes.contains(whole)
            || maintenanceActiveWholes.contains(whole)
    }

    func setAutomount(_ mode: NTFSPreferences.Mode, for v: Volume) {
        guard v.ntfs, v.canMount, !isDiskBusy(v.whole),
              volumes.contains(where: { $0.identity == v.identity }) else { return }
        guard !NTFSPreferences.hasClone(v, in: volumes) else { return }
        ntfsPreferences.set(mode, for: v)
        UserDefaults.standard.set(ntfsPreferences.saved, forKey: NTFSPreferences.defaultsKey)
        // This controls future requests only. Never interrupt an active transfer.
        mountQueue.forget([v.identity])
        schedule()
    }

    func releaseVolume(_ v: Volume, readOnly: Bool) {
        guard v.mounted, v.ntfs, v.canMount, !isDiskBusy(v.whole), !excludedWholes.contains(v.whole) else { return }
        suppressed.insert(v.identity)
        mountQueue.forget([v.identity])
        operation(L("ui.ntfs.unmount", "Unmount volume") + " · " + v.name, whole: v.whole, work: {
            releaseNTFSVolume(v, restoreReadOnly: readOnly)
        }, completed: { reply in
            if reply.ok {
                self.failedWriteNotes.removeValue(forKey: v.identity)
                self.recoveryNotes.removeValue(forKey: v.identity)
                self.sleepEjectedIdentities.remove(v.identity)
                self.sleepWasRWNTFS.remove(v.identity)
            } else {
                self.recoveryNotes[v.identity] = reply.message
            }
        })
    }

    func applyServiceStatus(_ status: Reply) {
        guard status.uncertain != true else { return }
        let configured = status.protocolVersion == ntfsProtocolVersion
        let outdated = status.protocolVersion.map { $0 < ntfsProtocolVersion } ?? false
        let denied = status.permissionRequired == true
        // The helper re-checks the previously denied device on status. Allow
        // one unattended retry per attachment, even if permission flaps.
        if status.ok && !denied && !deniedNTFS.isEmpty && auto {
            let retry = deniedNTFS.subtracting(retriedAfterGrant).subtracting(suppressed)
            mountQueue.forget(retry)
            retryAccess.formUnion(retry)
            retriedAfterGrant.formUnion(retry)
        }
        if ntfsOutdated != outdated { ntfsOutdated = outdated }
        if ntfsReady != status.ok { ntfsReady = status.ok }
        if ntfsConfigured != configured { ntfsConfigured = configured }
        if ntfsStatus != status.message { ntfsStatus = status.message }
        if ntfsPermissionRequired != denied { ntfsPermissionRequired = denied }
    }

    private var retriedAfterGrant = Set<String>()

    func recordPermission(_ reply: Reply, for v: Volume) {
        if reply.permissionRequired == true {
            deniedNTFS.insert(v.identity)
            retryAccess.remove(v.identity)
            ntfsPermissionRequired = true
            mountQueue.forget([v.identity])
        } else if reply.uncertain != true, deniedNTFS.remove(v.identity) != nil {
            retriedAfterGrant.remove(v.identity)
            retryAccess.remove(v.identity)
            ntfsPermissionRequired = !deniedNTFS.isEmpty
        }
    }

    // A successful daemon status call does not prove access to a particular disk.
    // Retry denied volumes on a deliberate refresh or return from System Settings.
    func retryDeniedVolumes() {
        let ids = deniedNTFS.subtracting(suppressed)
        guard !ids.isEmpty, auto else { return }
        mountQueue.forget(ids)
        retryAccess.formUnion(ids)
    }

    private var retryAccess = Set<String>()

    var diskGroups: [DiskGroup] {
        var order: [String] = []
        var grouped: [String: [Volume]] = [:]
        for v in volumes {
            if grouped[v.whole] == nil { order.append(v.whole) }
            grouped[v.whole, default: []].append(v)
        }
        return order.map { DiskGroup(whole: $0, volumes: grouped[$0] ?? []) }
    }

    private func canEjectGroup(_ group: DiskGroup) -> Bool {
        !isDiskBusy(group.whole) && !group.volumes.contains(where: \.hasLegacyExport)
    }

    var hasEjectableDrives: Bool {
        diskGroups.contains(where: canEjectGroup)
    }

    static func ejectAllExclusionKey(for v: Volume) -> String {
        let trimmedUUID = v.uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUUID.isEmpty {
            return trimmedUUID
        }
        return "whole:\(v.whole):\(v.name)"
    }

    func isExcludedFromEjectAll(_ v: Volume) -> Bool {
        excludedFromEjectAllIDs.contains(Self.ejectAllExclusionKey(for: v))
    }

    func isWholeExcludedFromEjectAll(_ whole: String) -> Bool {
        let matching = volumes.filter { $0.whole == whole }
        return matching.contains { isExcludedFromEjectAll($0) }
    }

    func isGroupExcludedFromEjectAll(_ group: DiskGroup) -> Bool {
        group.volumes.contains { isExcludedFromEjectAll($0) }
    }

    func toggleExcludeFromEjectAll(_ v: Volume) {
        let key = Self.ejectAllExclusionKey(for: v)
        if excludedFromEjectAllIDs.contains(key) {
            excludedFromEjectAllIDs.remove(key)
        } else {
            excludedFromEjectAllIDs.insert(key)
        }
    }

    func toggleExcludeWholeFromEjectAll(_ whole: String) {
        let matching = volumes.filter { $0.whole == whole }
        guard !matching.isEmpty else { return }
        if isWholeExcludedFromEjectAll(whole) {
            for v in matching {
                excludedFromEjectAllIDs.remove(Self.ejectAllExclusionKey(for: v))
            }
        } else {
            for v in matching {
                excludedFromEjectAllIDs.insert(Self.ejectAllExclusionKey(for: v))
            }
        }
    }

    func toggleExcludeGroupFromEjectAll(_ group: DiskGroup) {
        if isGroupExcludedFromEjectAll(group) {
            for v in group.volumes {
                excludedFromEjectAllIDs.remove(Self.ejectAllExclusionKey(for: v))
            }
        } else {
            for v in group.volumes {
                excludedFromEjectAllIDs.insert(Self.ejectAllExclusionKey(for: v))
            }
        }
    }

    var selectedVolume: Volume? {
        guard let selectedWhole,
              let group = diskGroups.first(where: { $0.whole == selectedWhole }) else {
            return nil
        }
        return group.volumes.first(where: \.mounted) ?? group.volumes.first
    }

    // Only explicit navigation should move the scroll view. A polling tick,
    // fallback selection or a tap on a visible row must not recenter the list.
    let revealDrive = PassthroughSubject<String, Never>()

    func reveal(_ whole: String) {
        if selectedWhole != whole { selectedWhole = whole }
        revealDrive.send(whole)
    }

    /// Preserve existing card order across different discovery paths. Keep
    /// only fresh records and append new drives after the visible ones.
    func applyVolumes(_ fresh: [Volume]) {
        let oldOrder = diskGroups.map(\.whole)
        var groups = Dictionary(grouping: fresh, by: \.whole)
        var ordered = [Volume]()
        for whole in oldOrder + fresh.map(\.whole) {
            guard let members = groups.removeValue(forKey: whole) else { continue }
            ordered += members.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        }
        if case .mount(let identity, let expectsWrite) = feedback {
            if let current = ordered.first(where: { $0.identity == identity }) {
                let lostWriteAccess = expectsWrite && (!current.accessKnown || current.readOnly)
                if !warning && (!current.mounted || current.hasConnectionIssue || lostWriteAccess) {
                    clearFeedback()
                }
            } else {
                clearFeedback()
            }
        }
        if volumes != ordered {
            // Access summaries are snapshots. A legacy export can disappear
            // without changing the current physical attachment identity.
            for next in ordered {
                guard let old = volumes.first(where: { $0.identity == next.identity }),
                      let report = healthReports[next.identity], report.kind != .hardwareRisk else { continue }
                if old.hasLegacyExport != next.hasLegacyExport ||
                    (next.ntfs && report.kind == .overview &&
                     (old.hasConnectionIssue != next.hasConnectionIssue || old.mount != next.mount || old.accessKnown != next.accessKnown || old.readOnly != next.readOnly)) {
                    healthReports.removeValue(forKey: next.identity)
                }
            }
            volumes = ordered
        }
        syncSelection()
    }

    func syncSelection() {
        let wholes = diskGroups.map(\.whole)
        guard !wholes.isEmpty else {
            if selectedWhole != nil { selectedWhole = nil }
            return
        }
        if let current = selectedWhole, wholes.contains(current) {
            return
        }
        selectedWhole = wholes.first
    }

    func moveSelection(delta: Int) {
        let groups = diskGroups
        guard !groups.isEmpty else {
            selectedWhole = nil
            return
        }
        guard let current = selectedWhole,
              let idx = groups.firstIndex(where: { $0.whole == current }) else {
            reveal(groups[delta >= 0 ? 0 : groups.count - 1].whole)
            return
        }
        let nextIndex = min(max(idx + delta, 0), groups.count - 1)
        reveal(groups[nextIndex].whole)
    }

    func selectDrive(atIndex index: Int) {
        let groups = diskGroups
        guard groups.indices.contains(index) else { return }
        reveal(groups[index].whole)
    }

    private static func lexicalPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        // Never call FileManager.fileExists or resolvingSymlinksInPath on mountpoints
        // (especially /Volumes/MountBridge-*) from the main thread: a stalled NFS mount
        // would freeze the UI on drag hover/drop.
        var normalized = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL.path
        if normalized == "/private/Volumes" {
            normalized = "/Volumes"
        } else if normalized.hasPrefix("/private/Volumes/") {
            normalized = String(normalized.dropFirst("/private".count))
        }
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func normalizedFilePath(_ path: String) -> String {
        let lex = lexicalPath(path)
        guard !lex.isEmpty else { return "" }
        if lex == "/Volumes" || lex.hasPrefix("/Volumes/") {
            return lex
        }
        var current = URL(fileURLWithPath: lex).standardizedFileURL
        var tail: [String] = []
        let fm = FileManager.default
        while current.path != "/" && !fm.fileExists(atPath: current.path) {
            let component = current.lastPathComponent
            if component.isEmpty || component == "/" {
                break
            }
            tail.append(component)
            current.deleteLastPathComponent()
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in tail.reversed() {
            resolved.appendPathComponent(component)
        }
        return lexicalPath(resolved.path)
    }

    static func volumeForDroppedURL(_ url: URL, volumes: [Volume]) -> Volume? {
        guard url.isFileURL else { return nil }
        let targetPath = normalizedFilePath(url.path)
        guard !targetPath.isEmpty,
              targetPath != "/",
              targetPath != "/System",
              !targetPath.hasPrefix("/System/") else {
            return nil
        }
        var bestMatch: Volume?
        var bestLength = -1
        for volume in volumes where !volume.internalDisk && volume.mounted {
            let mountPath = lexicalPath(volume.mount)
            guard !mountPath.isEmpty,
                  mountPath != "/",
                  mountPath != "/System",
                  !mountPath.hasPrefix("/System/") else {
                continue
            }
            if targetPath == mountPath || targetPath.hasPrefix(mountPath + "/") {
                if mountPath.count > bestLength {
                    bestLength = mountPath.count
                    bestMatch = volume
                }
            }
        }
        return bestMatch
    }

    @discardableResult
    func ejectDroppedURLs(_ urls: [URL]) -> Int {
        var matchedByWhole: [String: Volume] = [:]
        var orderedWholes: [String] = []
        for url in urls {
            guard let vol = Self.volumeForDroppedURL(url, volumes: volumes) else { continue }
            if matchedByWhole[vol.whole] == nil {
                matchedByWhole[vol.whole] = vol
                orderedWholes.append(vol.whole)
            }
        }
        guard !orderedWholes.isEmpty else { return 0 }
        let multiple = orderedWholes.count > 1
        if multiple {
            report(L("ui.msg.eject_all_started", "Safely ejecting %d external drives…", orderedWholes.count))
        }
        for whole in orderedWholes {
            if let vol = matchedByWhole[whole] {
                eject(vol, announce: !multiple)
            }
        }
        return orderedWholes.count
    }

    var ntfsBackendDisplayName: String {
        switch ntfsBackendKind {
        case NTFSBackendKind.fskit:
            return L("settings.ntfs.backend_fskit", "MountBridge FSKit Extension")
        case NTFSBackendKind.localNFS:
            return "MountBridge NFS · NTFS-3G"
        case NTFSBackendKind.fusetSystem:
            return L("settings.ntfs.backend_fuset_system", "FUSE-T (System)")
        case NTFSBackendKind.fusetBundled:
            return L("settings.ntfs.backend_fuset_bundled", "FUSE-T (Bundled)")
        default:
            return L("settings.ntfs.backend_none", "Not Installed")
        }
    }

    var effectiveNTFSCacheMode: NTFSCacheMode {
        ntfsBackendKind == NTFSBackendKind.localNFS ? .safe : ntfsCacheMode
    }

    var ntfsStatusSummary: String {
        if ntfsPermissionRequired {
            return L("ui.status.ntfs_permission_needed", "NTFS: Grant Full Disk Access")
        }
        if ntfsReady {
            if ntfsBackendKind == NTFSBackendKind.localNFS {
                return "NTFS · MountBridge NFS · " + L("ui.status.cache_safe_short", "Safe Cache")
            }
            if ntfsBackendKind == NTFSBackendKind.fskit {
                return L("ui.status.ntfs_ready_fskit", "NTFS: Ready · FSKit Module")
            }
            let cacheShort = effectiveNTFSCacheMode == .safe
                ? L("ui.status.cache_safe_short", "Safe Cache")
                : L("ui.status.cache_fast_short", "Fast Cache")
            return L("ui.status.ntfs_ready_summary", "NTFS: Ready · %@ · Guard Active", cacheShort)
        }
        if ntfsConfigured {
            return L("ui.status.ntfs_fallback_ro", "NTFS: Read-only fallback")
        }
        return L("ui.status.ntfs_setup_needed", "NTFS: Setup required")
    }

    deinit { stopObservers() }

    private func stopObservers() {
        debounce?.cancel(); debounce = nil
        wakeWorkItem?.cancel(); wakeWorkItem = nil
        recoveryTimer?.invalidate(); recoveryTimer = nil
        if let s = session { DASessionSetDispatchQueue(s, nil); session = nil }
        for obs in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        workspaceObservers.removeAll()
        for obs in appObservers { NotificationCenter.default.removeObserver(obs) }
        appObservers.removeAll()
    }

    func setLanguage(_ language: AppLanguage) {
        L10n.overrideLanguage = language
        appLanguage = language
        languageVersion += 1
        loginStatus()
        if !initialized {
            message = L("ui.status.checking_drives", "Checking connected drives…")
        } else if !busy && !warning {
            message = volumes.isEmpty
                ? L("ui.status.no_drives_hint", "No external drives connected.")
                : L("ui.status.drives_ready", "External drives ready.")
        }
        if initialized && !quitting && session != nil {
            refresh(userInitiated: false)
        }
    }

    func reloadProtectedBundleIDs() {
        protectedBundleIDs = Array(BlockerProtection.configuredBundleIDs()).sorted()
    }

    func addProtectedBundleID(_ id: String) {
        let cleaned = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var custom = Set(protectedBundleIDs).subtracting(BlockerProtection.defaultBundleIDs)
        if !BlockerProtection.defaultBundleIDs.contains(cleaned) {
            custom.insert(cleaned)
        }
        BlockerProtection.setCustomBundleIDs(Array(custom))
        reloadProtectedBundleIDs()
    }

    func removeProtectedBundleID(_ id: String) {
        guard !BlockerProtection.defaultBundleIDs.contains(id) else { return }
        var custom = Set(protectedBundleIDs).subtracting(BlockerProtection.defaultBundleIDs)
        custom.remove(id)
        BlockerProtection.setCustomBundleIDs(Array(custom))
        reloadProtectedBundleIDs()
    }

    func start() {
        // Clear any legacy stale suppressed sessions accumulated across reboots.
        UserDefaults.standard.removeObject(forKey: "suppressed")
        session = DASessionCreate(kCFAllocatorDefault)
        if let s = session {
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            DARegisterDiskAppearedCallback(s, nil, { _, ctx in
                if let ctx { Unmanaged<Model>.fromOpaque(ctx).takeUnretainedValue().schedule() }
            }, ctx)
            DARegisterDiskDisappearedCallback(s, nil, { disk, ctx in
                if let ctx {
                    let model = Unmanaged<Model>.fromOpaque(ctx).takeUnretainedValue()
                    if let name = DADiskGetBSDName(disk) { model.diskDisappeared(String(cString: name)) }
                    model.schedule()
                }
            }, ctx)
            DARegisterDiskDescriptionChangedCallback(
                s,
                nil,
                [kDADiskDescriptionVolumePathKey, kDADiskDescriptionVolumeKindKey] as CFArray,
                { _, _, ctx in
                    if let ctx { Unmanaged<Model>.fromOpaque(ctx).takeUnretainedValue().schedule() }
                },
                ctx
            )
            DASessionSetDispatchQueue(s, DispatchQueue.main)
        }
        workspaceObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleWillSleep()
            }
        )
        workspaceObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleDidWake()
            }
        )
        appObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.retryDeniedVolumes()
                self?.schedule()
            }
        )
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, !self.globalBusy, !self.refreshInFlight, !self.pausedForSleep, !self.quitting else { return }
            let needsPoll = self.windowVisible
                || !self.mountQueue.entries.isEmpty
                || self.ntfsPermissionRequired
                || self.volumes.contains { $0.mounted && $0.ntfs && $0.mount.hasPrefix("/Volumes/MountBridge-") }
                || !self.ejections.isEmpty
            if needsPoll { self.refresh(userInitiated: false) }
        }
        loginStatus()
        checkNTFSUpdate()
        let hotKeyRegistered = GlobalHotKeyManager.shared.apply(preset: globalEjectHotKey) { [weak self] in
            self?.ejectAll()
        }
        globalHotKeyConflict = !hotKeyRegistered
        refresh(userInitiated: true)
    }

    func handleWillSleep() {
        pausedForSleep = true
        debounce?.cancel()
        wakeWorkItem?.cancel()
        wakeWorkItem = nil

        // Snapshot disk groups and non-eject busy wholes BEFORE cancelling active ejections,
        // so disks with an in-progress eject wait are not skipped as "busy" and left mounted on sleep.
        let groupsSnapshot = diskGroups
        let protectedWholes = busyWholes
            .union(formattingWholes)
            .union(maintenanceWholes)
            .union(maintenanceActiveWholes)
        let blockAllForUnscopedFormat = formattingRunning && formattingWholes.isEmpty
        let hasGlobalBusy = globalBusy

        cancelAllEjections()
        guard ejectOnSleep, !quitting, !hasGlobalBusy, !blockAllForUnscopedFormat else { return }

        let targets = groupsSnapshot.filter { group in
            !protectedWholes.contains(group.whole)
                && !isGroupExcludedFromEjectAll(group)
                && !group.volumes.contains(where: \.hasLegacyExport)
                && group.volumes.contains(where: \.mounted)
        }
        guard !targets.isEmpty else { return }

        let wholesToUnmount = targets.map(\.whole)
        let mountedVolumes = targets.flatMap(\.volumes).filter(\.mounted)
        let idsToRemount = Set(mountedVolumes.map(\.identity))
        let tracker = SleepReleaseTracker()
        sleepEjectedIdentities.subtract(idsToRemount)
        sleepWasRWNTFS.subtract(idsToRemount)
        mountQueue.forget(idsToRemount)
        let volumesSnapshot = targets.flatMap(\.volumes)

        report(L("ui.msg.sleep_ejecting", "Safely ejecting external drives before sleep…"))

        // Wait synchronously inside the willSleepNotification callback (bounded to 8.0s)
        // so macOS does not enter sleep before external volumes finish unmounting.
        // Never run unbounded recursive junk cleanup here, and cancel any unfinished
        // background task immediately on timeout or wake so zombie threads cannot unmount post-wake.
        sleepCancellation?.cancel()
        let token = EjectCancellation()
        sleepCancellation = token

        let group = DispatchGroup()
        for whole in wholesToUnmount where validWholeDisk(whole) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                guard !token.cancelled else { return }
                let siblings = volumesSnapshot.filter { $0.whole == whole }
                var localNTFSFailed = false
                for sibling in siblings {
                    guard !token.cancelled else { return }
                    if let receipt = localNTFSReceipt(sibling.id), receipt.identity == sibling.identity {
                        let reply = unmountLocalNTFSWithDrain(sibling, cancellation: token, maxWait: 5)
                        if !reply.ok || reply.uncertain == true {
                            tracker.finish(whole, reply)
                            localNTFSFailed = true
                            break
                        }
                    }
                }
                guard !token.cancelled, !localNTFSFailed, reverifiedUnmountTarget(siblings), !token.cancelled else { return }
                // External APFS volumes reside on synthesized container disks (e.g. disk5s1 backed by whole disk4).
                // Unmount single-store non-startup synthesized APFS containers before unmounting the physical whole disk.
                let containerIDs = Set(siblings.map { wholeDiskKey(for: $0.id) }).subtracting([whole])
                var containerFailure: CommandResult? = nil
                if !containerIDs.isEmpty,
                   let allTrees = plist(["list", "-plist"], timeout: 4)?["AllDisksAndPartitions"] as? [[String: Any]] {
                    let protected = startupPhysicalDevices(allTrees)
                    for tree in allTrees {
                        guard !token.cancelled else { return }
                        guard let cid = tree["DeviceIdentifier"] as? String,
                              containerIDs.contains(cid),
                              validWholeDisk(cid),
                              !protected.contains(cid) else { continue }
                        let stores = tree["APFSPhysicalStores"] as? [[String: Any]] ?? []
                        let singleStoreOwned = stores.count == 1 && stores.allSatisfy { store in
                            let dev = store["DeviceIdentifier"] as? String ?? ""
                            return dev == whole || dev.hasPrefix(whole + "s")
                        }
                        if singleStoreOwned {
                            let res = run("/usr/sbin/diskutil", ["unmountDisk", cid], timeout: 5)
                            if res.code != 0 || res.timedOut {
                                containerFailure = res
                                break
                            }
                        }
                    }
                }
                guard !token.cancelled else { return }
                if let failure = containerFailure {
                    tracker.finish(whole, Reply(ok: false, message: explain(failure), uncertain: failure.timedOut))
                    return
                }
                let result = run("/usr/sbin/diskutil", ["unmountDisk", whole], timeout: 5)
                let ok = result.code == 0 && !result.timedOut
                tracker.finish(whole, Reply(ok: ok, message: ok ? "" : explain(result), uncertain: result.timedOut))
            }
        }
        if group.wait(timeout: .now() + 8.0) == .timedOut {
            token.cancel()
        }
        let plan = tracker.plan(for: mountedVolumes, suppressed: suppressed)
        sleepEjectedIdentities.formUnion(plan.pending)
        sleepWasRWNTFS.formUnion(plan.writable)
        suppressed.formUnion(plan.blocked.keys)
        for (id, message) in plan.blocked { recoveryNotes[id] = message }
        if let reason = plan.blocked.values.first { report(reason, error: true) }
    }

    func handleDidWake() {
        pausedForSleep = false
        sleepCancellation?.cancel()
        sleepCancellation = nil
        wakeWorkItem?.cancel()
        wakeWorkItem = nil

        guard !sleepEjectedIdentities.isEmpty else {
            schedule()
            return
        }

        report(L("ui.msg.wake_remounting", "Remounting external drives after wake…"))
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pausedForSleep, !self.quitting else { return }
            self.wakeWorkItem = nil
            let pendingIDs = self.sleepEjectedIdentities
            let rwNTFSIDs = self.sleepWasRWNTFS
            guard !pendingIDs.isEmpty else {
                self.refresh(userInitiated: false)
                return
            }
            self.diskOpQueue.async {
                guard !self.pausedForSleep, !self.quitting else { return }
                // Re-read verified external physical inventory and mount ONLY matching volume identities.
                let inv = Inventory.read(timeout: 15)
                guard !self.pausedForSleep, !self.quitting else { return }
                guard inv.error == nil else {
                    DispatchQueue.main.async {
                        if !self.pausedForSleep && !self.quitting {
                            self.refresh(userInitiated: false)
                        }
                    }
                    return
                }

                let presentIDs = Set(inv.volumes.map(\.identity))
                let missingIDs = pendingIDs.subtracting(presentIDs)
                if !missingIDs.isEmpty {
                    DispatchQueue.main.async {
                        self.sleepEjectedIdentities.subtract(missingIDs)
                        self.sleepWasRWNTFS.subtract(missingIDs)
                        self.mountQueue.forget(missingIDs)
                    }
                }

                for vol in inv.volumes where pendingIDs.contains(vol.identity) {
                    guard !self.pausedForSleep, !self.quitting else { break }

                    let behavior = DispatchQueue.main.sync { self.ntfsPreferences.mode(vol) }
                    if behavior == .manual {
                        DispatchQueue.main.async {
                            self.sleepEjectedIdentities.remove(vol.identity)
                            self.sleepWasRWNTFS.remove(vol.identity)
                        }
                        continue
                    }
                    let needsRWUpgrade = behavior == .automatic && vol.mounted
                        && vol.ntfs
                        && vol.readOnly
                        && rwNTFSIDs.contains(vol.identity)

                    if vol.mounted && !needsRWUpgrade {
                        DispatchQueue.main.async {
                            self.sleepEjectedIdentities.remove(vol.identity)
                            self.sleepWasRWNTFS.remove(vol.identity)
                            self.mountQueue.forget([vol.identity])
                        }
                        continue
                    }

                    guard vol.canMount else {
                        DispatchQueue.main.async {
                            self.sleepEjectedIdentities.remove(vol.identity)
                            self.sleepWasRWNTFS.remove(vol.identity)
                        }
                        continue
                    }

                    // Claim busyWholes on main before mounting so manual Eject/Format cannot race wake remount.
                    let claim: (claimed: Bool, writerReady: Bool) = DispatchQueue.main.sync {
                        guard !self.pausedForSleep, !self.quitting, !self.isDiskBusy(vol.whole) else {
                            return (false, false)
                        }
                        guard self.sleepEjectedIdentities.contains(vol.identity),
                              self.ntfsPreferences.mode(vol) == behavior else { return (false, false) }
                        if needsRWUpgrade && !self.ntfsReady {
                            self.sleepEjectedIdentities.remove(vol.identity)
                            self.sleepWasRWNTFS.remove(vol.identity)
                            self.mountQueue.forget([vol.identity])
                            return (false, false)
                        }
                        self.busyWholes.insert(vol.whole)
                        return (true, self.ntfsReady && behavior == .automatic &&
                                !self.deniedNTFS.contains(vol.identity) && !self.suppressed.contains(vol.identity))
                    }
                    guard claim.claimed else { continue }

                    let reply: Reply
                    if !self.pausedForSleep && !self.quitting {
                        if vol.ntfs && rwNTFSIDs.contains(vol.identity) && claim.writerReady {
                            reply = mountNTFSWithHandoff(vol)
                        } else {
                            reply = mountNative(vol, readOnly: vol.ntfs)
                        }
                    } else {
                        reply = Reply(ok: false, message: "")
                    }

                    DispatchQueue.main.sync {
                        self.busyWholes.remove(vol.whole)
                        if reply.ok && !self.pausedForSleep {
                            self.sleepEjectedIdentities.remove(vol.identity)
                            self.sleepWasRWNTFS.remove(vol.identity)
                            self.mountQueue.forget([vol.identity])
                            self.recoveryNotes.removeValue(forKey: vol.identity)
                            self.failedWriteNotes.removeValue(forKey: vol.identity)
                        } else if !self.pausedForSleep && !self.quitting {
                            self.sleepEjectedIdentities.remove(vol.identity)
                            self.sleepWasRWNTFS.remove(vol.identity)
                            self.recordPermission(reply, for: vol)
                            self.recoveryNotes[vol.identity] = reply.message
                            if reply.uncertain == true { self.suppressed.insert(vol.identity) }
                        }
                    }
                }

                DispatchQueue.main.async {
                    if !self.pausedForSleep && !self.quitting {
                        self.refresh(userInitiated: false)
                    }
                }
            }
        }
        wakeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func loginStatus() {
        switch SMAppService.mainApp.status {
        case .enabled:
            loginEnabled = true
            loginRequiresApproval = false
            login = L("ui.login.enabled", "Enabled")
        case .requiresApproval:
            loginEnabled = false
            loginRequiresApproval = true
            login = L("ui.login.requires_approval", "Needs approval in System Settings")
        default:
            loginEnabled = false
            loginRequiresApproval = false
            login = L("ui.login.disabled", "Off")
        }
    }

    func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            report(L("ui.login.error", "Launch at Login: %@", error.localizedDescription), error: true)
        }
        loginStatus()
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    func schedule() {
        guard !pausedForSleep, !quitting else { return }
        debounce?.cancel()
        let job = DispatchWorkItem { [weak self] in self?.refresh(userInitiated: false) }
        debounce = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: job)
    }

    func report(_ text: String, error: Bool = false) {
        message = text
        warning = error
        let stamp = Date().formatted(Date.FormatStyle(date: .numeric, time: .standard, locale: Locale(identifier: L10n.resolvedLanguageCode)))
        events.insert(stamp + " · " + text, at: 0)
        if events.count > 80 { events.removeLast(events.count - 80) }
    }

    private func clearFeedback() {
        message = ""
        warning = false
    }

    func dismissFeedback() {
        clearFeedback()
    }

    func dismissRecoveryNote(for identity: String) {
        recoveryNotes.removeValue(forKey: identity)
        failedWriteNotes.removeValue(forKey: identity)
    }

    func reportDriveResult(
        _ text: String,
        identity: String? = nil,
        whole: String,
        error: Bool = false,
        lifetime: TimeInterval = 8
    ) {
        report(text, error: error)
        feedback = .drive(identity: identity, whole: whole)
        guard !error, lifetime > 0 else { return }
        let revision = feedbackRevision
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) { [weak self] in
            guard let self, self.feedbackRevision == revision, !self.warning else { return }
            self.clearFeedback()
        }
    }

    func reportTransient(_ text: String, lifetime: TimeInterval = 8) {
        report(text, error: false)
        guard lifetime > 0 else { return }
        let revision = feedbackRevision
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) { [weak self] in
            guard let self, self.feedbackRevision == revision, !self.warning else { return }
            self.clearFeedback()
        }
    }

    // Only the operation that produced a success banner can expire it.
    // A later failure with identical text must remain visible and logged.
    func reportMountResult(_ reply: Reply, identity: String, expectsWrite: Bool = false, lifetime: TimeInterval = 8) {
        report(reply.message, error: !reply.ok)
        feedback = .mount(identity, expectsWrite: expectsWrite)
        guard reply.ok else { return }
        let revision = feedbackRevision
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) { [weak self] in
            guard let self, self.feedbackRevision == revision, !self.warning else { return }
            self.clearFeedback()
        }
    }

    func updateInventoryNotice(_ notice: String?) {
        if let notice {
            if warning {
                guard case .inventory = feedback, message != notice else { return }
            }
            report(notice, error: true)
            feedback = .inventory
        } else if case .inventory = feedback {
            clearFeedback()
        }
    }

    func refresh(userInitiated: Bool = true) {
        guard !quitting else { return }
        if userInitiated { pendingManualRefresh = true }
        guard !globalBusy, !refreshInFlight else { pendingRefresh = true; return }
        let userInitiated = pendingManualRefresh
        pendingManualRefresh = false
        if userInitiated { retryDeniedVolumes() }
        refreshInFlight = true
        let showSpinner = userInitiated || !initialized
        if showSpinner && !refreshing {
            refreshing = true
        }
        worker.async {
            let inv = Inventory.read()
            let ntfs = ntfsServiceStatus()
            let hasGuardLog = FileManager.default.fileExists(atPath: "/Library/Logs/MountBridge/guard.log")
            let localBridge = ntfsUsesLocalBridge
            let backend = ntfs.backendKind ?? detectedNTFSBackendKind()
            DispatchQueue.main.async {
                self.applyServiceStatus(ntfs)
                if self.ntfsBackendKind != backend { self.ntfsBackendKind = backend }
                if self.guardLogExists != hasGuardLog { self.guardLogExists = hasGuardLog }
                if self.usesLocalBridge != localBridge { self.usesLocalBridge = localBridge }
                self.refreshInFlight = false
                if self.refreshing { self.refreshing = false }
                if self.pendingRefresh { self.pendingRefresh = false; self.schedule() }
                guard !self.quitting else { return }
                guard inv.error == nil else {
                    if userInitiated { self.updateInventoryNotice(inv.error) }
                    return
                }
                let ids = Set(inv.volumes.map(\.identity))
                let filteredRecovery = self.recoveryNotes.filter { ids.contains($0.key) }
                if filteredRecovery.count != self.recoveryNotes.count { self.recoveryNotes = filteredRecovery }
                let filteredFailed = self.failedWriteNotes.filter { ids.contains($0.key) }
                if filteredFailed.count != self.failedWriteNotes.count { self.failedWriteNotes = filteredFailed }
                let filteredHealth = self.healthReports.filter { ids.contains($0.key) }
                if filteredHealth.count != self.healthReports.count { self.healthReports = filteredHealth }
                let filteredRescue = self.rescueResults.filter { ids.contains($0.key) }
                if filteredRescue.count != self.rescueResults.count { self.rescueResults = filteredRescue }
                let filteredFS = self.resolvedVolumeFS.filter { ids.contains($0.key) }
                if filteredFS.count != self.resolvedVolumeFS.count { self.resolvedVolumeFS = filteredFS }
                self.clearHealedNotes(inv.volumes)
                // A transient incomplete inventory is not a physical reconnect.
                // Suppression is cleared by disappearance events or a new IOKit session.
                self.applyVolumes(inv.volumes)
                self.clearReconnectedSuccesses(inv)
                let wasInitialized = self.initialized
                if !wasInitialized {
                    self.initialized = true
                    self.report(
                        inv.volumes.isEmpty
                            ? L("ui.status.connect_drive", "Connect an external drive or USB flash drive")
                            : L("ui.status.drives_ready", "External drives detected. Open files or safely eject anytime.")
                    )
                }
                self.updateInventoryNotice(inv.notice)
                if !wasInitialized || userInitiated {
                    self.loginStatus()
                }
                guard self.auto, !self.pausedForSleep, !self.globalBusy else { return }
                let blocked = self.suppressed.union(self.sleepEjectedIdentities).union(self.deniedNTFS.subtracting(self.retryAccess))
                self.mountQueue.observe(inv.volumes, writerReady: self.ntfsReady, suppressed: blocked,
                                        now: ProcessInfo.processInfo.systemUptime, preferences: self.ntfsPreferences)
                self.autoMountNext()
            }
        }
    }

    func autoMountNext() {
        guard auto, !pausedForSleep, !quitting, !globalBusy else { return }
        while let v = mountQueue.next(volumes, excluding: excludedWholes, now: ProcessInfo.processInfo.systemUptime) {
            guard !suppressed.contains(v.identity), !sleepEjectedIdentities.contains(v.identity), !deniedNTFS.contains(v.identity) || retryAccess.contains(v.identity),
                  ntfsPreferences.eligible(v, writerReady: ntfsReady) else {
                mountQueue.forget([v.identity])
                continue
            }
            retryAccess.remove(v.identity)
            mount(v, readOnly: ntfsPreferences.mode(v) == .readOnly, automatic: true) { self.autoMountNext() }
            break
        }
    }

    func operation(
        _ title: String,
        whole: String? = nil,
        mountFeedback: (identity: String, expectsWrite: Bool)? = nil,
        work: @escaping () -> Reply,
        done: (() -> Void)? = nil,
        completed: ((Reply) -> Void)? = nil
    ) {
        operationWithProgress(
            title,
            whole: whole,
            mountFeedback: mountFeedback,
            work: { _ in work() },
            done: done,
            completed: completed
        )
    }

    func operationWithProgress(
        _ title: String,
        whole: String? = nil,
        mountFeedback: (identity: String, expectsWrite: Bool)? = nil,
        work: @escaping (@escaping (String) -> Void) -> Reply,
        done: (() -> Void)? = nil,
        completed: ((Reply) -> Void)? = nil
    ) {
        if let whole {
            guard !isDiskBusy(whole) else { done?(); return }
            busyWholes.insert(whole)
        } else {
            guard !globalBusy else { done?(); return }
            globalBusy = true
        }
        message = title
        warning = false
        let queue = whole != nil ? diskOpQueue : worker
        queue.async {
            let r = work { text in
                DispatchQueue.main.async {
                    if let whole, !self.busyWholes.contains(whole) { return }
                    if whole == nil && !self.globalBusy { return }
                    self.message = text
                    self.warning = false
                }
            }
            DispatchQueue.main.async {
                if let mountFeedback {
                    self.reportMountResult(r, identity: mountFeedback.identity,
                                           expectsWrite: mountFeedback.expectsWrite && r.code != ReplyCode.readOnlyFallback)
                } else if let whole {
                    self.reportDriveResult(r.message, whole: whole, error: !r.ok)
                } else {
                    self.report(r.message, error: !r.ok)
                }
                if r.permissionRequired == true && whole == nil {
                    self.ntfsPermissionRequired = true
                    self.ntfsReady = false
                }
                completed?(r)
                if self.quitting {
                    if let whole { self.busyWholes.remove(whole) } else { self.globalBusy = false }
                    done?()
                    return
                }
                self.worker.async {
                    let inv = Inventory.read()
                    DispatchQueue.main.async {
                        if let whole { self.busyWholes.remove(whole) } else { self.globalBusy = false }
                        if inv.error == nil {
                            self.applyVolumes(inv.volumes)
                            self.clearReconnectedSuccesses(inv)
                            self.clearHealedNotes(inv.volumes)
                        }
                        if self.pendingRefresh { self.pendingRefresh = false; self.schedule() }
                        done?()
                    }
                }
            }
        }
    }

    func mount(_ v: Volume, readOnly: Bool, automatic: Bool = false, done: (() -> Void)? = nil) {
        guard !isDiskBusy(v.whole), !excludedWholes.contains(v.whole) else { done?(); return }
        guard !v.hasLegacyExport else {
            report(diskPilotConflictMessage, error: true)
            done?()
            return
        }
        guard v.supported, !v.locked else {
            report(L("ui.msg.unsupported_mount", "This format requires a separate driver or unlocking in Disk Utility."), error: true)
            done?()
            return
        }
        let readOnly = readOnly || (!v.mounted && ntfsPreferences.mode(v) == .readOnly)
        if !automatic {
            sleepEjectedIdentities.remove(v.identity)
            sleepWasRWNTFS.remove(v.identity)
            if readOnly {
                // Respect explicit Read-Only requests so AutoMountQueue does not immediately remount NTFS RW.
                suppressed.insert(v.identity)
            } else {
                suppressed.remove(v.identity)
            }
            mountQueue.forget([v.identity])
        }
        ejections.removeValue(forKey: v.whole)
        let useNTFSWriter = v.ntfs && !readOnly && ntfsReady
        operationWithProgress(
            L("ui.msg.mounting", "Mounting \"%@\"…", v.name),
            whole: v.whole,
            mountFeedback: (v.identity, useNTFSWriter),
            work: { progress in
                if useNTFSWriter {
                    return mountNTFSWithHandoff(v, progress: progress)
                }
                return mountNative(v, readOnly: readOnly)
            },
            done: done,
            completed: { reply in
                if useNTFSWriter {
                    self.recordPermission(reply, for: v)
                    if reply.uncertain == true { self.suppressed.insert(v.identity) }
                }
                // Structured code check — never couple business logic to localized text!
                let noteworthy = !reply.ok
                    || readOnly
                    || reply.code == ReplyCode.journalRecovered
                    || reply.code == ReplyCode.readOnlyFallback
                    || reply.code == ReplyCode.permissionRequired
                    || reply.code == ReplyCode.uncertain
                if noteworthy {
                    self.recoveryNotes[v.identity] = reply.message
                } else {
                    self.recoveryNotes.removeValue(forKey: v.identity)
                }
                if !reply.ok && !readOnly && v.ntfs {
                    self.failedWriteNotes[v.identity] = reply.message
                } else {
                    self.failedWriteNotes.removeValue(forKey: v.identity)
                }
                if reply.ok {
                    self.sleepEjectedIdentities.remove(v.identity)
                    self.sleepWasRWNTFS.remove(v.identity)
                }
                if automatic {
                    self.mountQueue.complete(v.identity, reply: reply, now: ProcessInfo.processInfo.systemUptime)
                    if reply.permissionRequired == true { self.mountQueue.forget([v.identity]) }
                }
            }
        )
    }

    func eject(_ v: Volume, announce: Bool = true) {
        guard !isDiskBusy(v.whole), !excludedWholes.contains(v.whole) else { return }
        guard !volumes.contains(where: { $0.whole == v.whole && $0.hasLegacyExport }) else {
            report(diskPilotConflictMessage, error: true)
            return
        }
        let siblings = Set(volumes.filter { $0.whole == v.whole }.map(\.identity))
        sleepEjectedIdentities.subtract(siblings)
        sleepWasRWNTFS.subtract(siblings)
        suppressed.formUnion(siblings)
        mountQueue.forget(Set(volumes.filter { $0.whole == v.whole }.map(\.identity)))
        let token = EjectCancellation()
        let protectedIDs = Set(protectedBundleIDs).union(BlockerProtection.defaultBundleIDs)
        let helperReadyForScan = ntfsConfigured || ntfsReady
        let releaser = closeBlockers ? BlockerReleaser(protectedBundleIDs: protectedIDs, cancelled: { token.cancelled }) : nil
        let shouldCleanJunk = cleanJunkBeforeEject
        ejectTokens[v.whole] = token
        ejections[v.whole] = EjectCard(
            whole: v.whole,
            name: v.name,
            message: L("ui.msg.eject_checking", "Checking drive…"),
            running: true,
            warning: false,
            identity: v.identity
        )
        if announce {
            reportDriveResult(
                L("ui.msg.eject_accepted", "Ejection requested for \"%@\". All partitions on this drive will be unmounted together.", v.name),
                whole: v.whole,
                error: false
            )
        }
        diskOpQueue.async {
            var environment = ejectEnvironment(v, cancellation: token, cleanJunkBeforeEject: shouldCleanJunk)
            environment.inspectBlockers = { mounts, failure in
                inspectLiveBlockers(
                    whole: v.whole,
                    mounts: mounts,
                    failure: failure,
                    helperReady: helperReadyForScan,
                    protectedBundleIDs: protectedIDs
                )
            }
            environment.releaseStatelessHelpers = { blockers, mounts in
                releaseStatelessPreviewHelpers(blockers, mounts: mounts, cancelled: { token.cancelled })
            }
            if let releaser { environment.releaseBlockers = { releaser.release($0) } }
            let result = EjectEngine().perform(environment: environment, cancellation: token) { progress in
                DispatchQueue.main.async {
                    guard self.ejectTokens[v.whole] === token else { return }
                    self.ejections[v.whole]?.message = progress.message
                    if !progress.blockers.isEmpty || !progress.mounts.isEmpty {
                        if let current = self.ejections[v.whole],
                           Set(current.mounts) != Set(progress.mounts)
                            || current.blockers.filter(\.canForceStop) != progress.blockers.filter(\.canForceStop) {
                            self.ejections[v.whole]?.confirmingForceStop = false
                        }
                        self.ejections[v.whole]?.blockers = progress.blockers
                        self.ejections[v.whole]?.mounts = progress.mounts
                    }
                }
            }
            DispatchQueue.main.async {
                guard self.ejectTokens[v.whole] === token else { return }
                self.ejectTokens.removeValue(forKey: v.whole)
                self.ejections[v.whole] = EjectCard(
                    whole: v.whole,
                    name: v.name,
                    message: result.message,
                    running: false,
                    warning: !result.ok,
                    identity: v.identity
                )
                let eventMessage = L("ui.msg.volume_event", "“%@”: %@", v.name, result.message)
                self.reportDriveResult(eventMessage, whole: v.whole, error: !result.ok)
                if result.ok {
                    NotificationManager.send(
                        id: "eject-ok-\(v.whole)-\(UUID().uuidString)",
                        title: L("ui.notif.eject_ok.title", "Safe to Unplug"),
                        body: eventMessage
                    )
                } else if result.outcome != .cancelled {
                    NotificationManager.send(
                        id: "eject-fail-\(v.whole)-\(UUID().uuidString)",
                        title: L("ui.notif.eject_fail.title", "Could Not Eject Drive"),
                        body: eventMessage
                    )
                }
                if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
                self.refresh(userInitiated: false)
            }
        }
    }

    func ejectAll() {
        let idleGroups = diskGroups.filter(canEjectGroup)
        guard !idleGroups.isEmpty else { return }
        let targets = idleGroups.compactMap { group -> Volume? in
            guard !isGroupExcludedFromEjectAll(group), let primary = group.volumes.first else { return nil }
            return primary
        }
        if targets.isEmpty {
            report(L("ui.msg.all_excluded", "All connected drives are excluded from Eject All. Eject individual drives if needed."))
            return
        }
        let multiple = targets.count > 1
        if multiple {
            report(L("ui.msg.eject_all_started", "Safely ejecting %d external drives…", targets.count))
        }
        for volume in targets {
            eject(volume, announce: !multiple)
        }
    }

    func cancelEjection(_ whole: String) {
        ejectTokens[whole]?.cancel()
        ejections[whole]?.confirmingForceStop = false
        ejections[whole]?.message = L(
            "ui.msg.eject_cancelling",
            "Stopping wait. An already sent macOS request may still finish; wait for the result."
        )
    }

    func requestForceStopConfirmation(for whole: String) {
        guard let card = ejections[whole], card.running, !card.stoppingBlockers,
              card.blockers.contains(where: \.canForceStop) else { return }
        ejections[whole]?.confirmingForceStop = true
    }

    func cancelForceStopConfirmation(for whole: String) {
        ejections[whole]?.confirmingForceStop = false
    }

    func stopEjectionBlockers(for whole: String, force: Bool) {
        guard let card = ejections[whole], card.running, !card.stoppingBlockers,
              let token = ejectTokens[whole], !token.cancelled,
              !force || card.confirmingForceStop,
              let selected = volumes.first(where: { $0.whole == whole && $0.identity == card.identity }) else { return }
        let targets = card.blockers.filter { force ? $0.canForceStop : $0.canGentleStop }
        guard !targets.isEmpty, !card.mounts.isEmpty else { return }
        let protectedIDs = Set(protectedBundleIDs).union(BlockerProtection.defaultBundleIDs)
        let mounts = card.mounts

        ejections[whole]?.stoppingBlockers = true
        ejections[whole]?.confirmingForceStop = false
        ejections[whole]?.stopStatusMessage = L(
            "eject.blocker.stopping",
            "Stopping selected processes and retrying safe ejection…"
        )

        diskOpQueue.async {
            let stopReport: BlockerStopReport
            if token.cancelled {
                stopReport = BlockerStopReport()
            } else if force {
                if case let .present(_, currentMounts) = ejectSnapshot(selected),
                   Set(currentMounts) == Set(mounts) {
                    stopReport = quicklyStopReadBlockers(
                        targets, mounts: mounts, protectedBundleIDs: protectedIDs,
                        canContinue: { !token.cancelled }
                    )
                } else {
                    stopReport = BlockerStopReport()
                }
            } else {
                stopReport = stopBlockingProcesses(
                    targets, mounts: mounts, force: false, protectedBundleIDs: protectedIDs,
                    cancelled: { token.cancelled }
                )
            }
            // Only ordinary EjectEngine retries run the unmount/flush sequence.
            if stopReport.anySignaled { token.wake() }
            DispatchQueue.main.async {
                guard self.ejectTokens[whole] === token else { return }
                self.ejections[whole]?.stoppingBlockers = false
                let status = stopReport.summary.isEmpty
                    ? L("blocker.stop.none_eligible", "No stoppable user processes remain on this drive.")
                    : stopReport.summary
                self.ejections[whole]?.stopStatusMessage = status
                if stopReport.anySignaled {
                    let stamp = Date().formatted(Date.FormatStyle(date: .numeric, time: .standard, locale: Locale(identifier: L10n.resolvedLanguageCode)))
                    self.events.insert(stamp + " · " + stopReport.summary, at: 0)
                    if self.events.count > 80 { self.events.removeLast(self.events.count - 80) }
                }
            }
        }
    }

    func cancelAllEjections() {
        for whole in Array(ejectTokens.keys) { cancelEjection(whole) }
    }

    func prepareToQuit() {
        quitting = true
        pausedForSleep = true
        GlobalHotKeyManager.shared.unregister()
        stopObservers()
        sleepCancellation?.cancel()
        sleepCancellation = nil
        for token in rescueTokensByWhole.values {
            token.cancel()
        }
        for token in verifyTokensByWhole.values {
            token.cancel()
        }
        cancelAllEjections()
    }

    /// A "write blocked" note must not outlive the problem: once the same volume
    /// is mounted with write access (by a later attempt, the service or another
    /// MountBridge window), its note and a matching banner are cleared.
    func clearHealedNotes(_ volumes: [Volume]) {
        for id in writableAgain(failedWriteNotes, volumes: volumes) {
            let old = failedWriteNotes.removeValue(forKey: id)
            if recoveryNotes[id] == old { recoveryNotes.removeValue(forKey: id) }
            if warning, case .mount(let owner, _) = feedback, owner == id, message == old,
               let v = volumes.first(where: { $0.identity == id }) {
                let text = L("ui.msg.ntfs_write_enabled", "\"%@\": NTFS write access enabled.", v.name)
                reportMountResult(Reply(ok: true, message: text), identity: id, expectsWrite: true)
            }
        }
    }

    func clearReconnectedSuccesses(_ inventory: Inventory) {
        let stale = ejections.values.filter { card in
            !card.running && !card.warning && (
                inventory.volumes.contains { $0.whole == card.whole && $0.mounted }
                    || (inventory.wholes.contains(card.whole)
                        && (card.identity == nil || !inventory.volumes.contains { $0.identity == card.identity }))
            )
        }
        for card in stale { ejections.removeValue(forKey: card.whole) }
        if !stale.isEmpty {
            report(L("ui.msg.reconnected", "New connection detected. Eject the drive again before unplugging the cable."))
        }
    }

    func diskDisappeared(_ id: String) {
        guard !quitting else { return }
        let whole = wholeDiskKey(for: id)
        if let token = ejectTokens[id] ?? ejectTokens[whole] {
            token.wake()
        }
        let removed = Set(volumes.filter { $0.id == id || $0.whole == id }.map(\.identity))
        switch feedback {
        case .mount(let identity, _) where removed.contains(identity):
            clearFeedback()
        case .drive(let identity, let ownerWhole) where ownerWhole == id || ownerWhole == whole || (identity != nil && removed.contains(identity!)):
            clearFeedback()
        default:
            break
        }
        retriedAfterGrant.subtract(removed)
        deniedNTFS.subtract(removed)
        retryAccess.subtract(removed)
        ntfsPreferences.forgetSessions(removed)
        suppressed.subtract(removed)
        sleepEjectedIdentities.subtract(removed)
        sleepWasRWNTFS.subtract(removed)
        mountQueue.forget(removed)
        for key in removed {
            healthReports.removeValue(forKey: key)
            rescueResults.removeValue(forKey: key)
            recoveryNotes.removeValue(forKey: key)
            failedWriteNotes.removeValue(forKey: key)
            resolvedVolumeFS.removeValue(forKey: key)
        }
        if let card = ejections[id], !card.running {
            ejections.removeValue(forKey: id)
            if !card.warning {
                reportTransient(L("ui.msg.disconnected", "Drive disconnected from Mac. Eject it again next time before unplugging."))
            }
        } else if whole != id, let card = ejections[whole], !card.running {
            let otherPartitionsRemaining = volumes.contains { $0.whole == whole && $0.id != id }
            if !otherPartitionsRemaining {
                ejections.removeValue(forKey: whole)
                if !card.warning {
                    reportTransient(L("ui.msg.disconnected", "Drive disconnected from Mac. Eject it again next time before unplugging."))
                }
            }
        }
    }

    func isEjecting(_ volume: Volume) -> Bool { ejections[volume.whole]?.running == true }
    func isEjectingWhole(_ whole: String) -> Bool { ejections[whole]?.running == true }

    func open(_ v: Volume) {
        guard !isEjecting(v) else {
            report(L("ui.msg.ejection_in_progress", "Ejection is in progress for this drive."), error: true)
            return
        }
        if let advice = v.connectionAdvice {
            report(advice, error: true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let n = sameVolume(v)
            DispatchQueue.main.async {
                guard let n, n.mounted else {
                    self.report(L("ui.msg.volume_unmounted", "Volume is no longer mounted."), error: true)
                    return
                }
                if let advice = n.connectionAdvice {
                    self.report(advice, error: true)
                    return
                }
                NSWorkspace.shared.open(URL(fileURLWithPath: n.mount, isDirectory: true))
            }
        }
    }

    func copyPath(_ v: Volume) {
        guard !isEjecting(v) else {
            report(L("ui.msg.ejection_in_progress", "Ejection is in progress for this drive."), error: true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let n = sameVolume(v)
            DispatchQueue.main.async {
                guard let n, n.mounted else {
                    self.report(L("ui.msg.volume_unmounted", "Volume is no longer mounted."), error: true)
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(n.mount, forType: .string)
                self.reportTransient(L("ui.msg.path_copied", "Mount path copied to clipboard."), lifetime: 5)
            }
        }
    }

    func copyDeviceID(_ v: Volume) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("/dev/\(v.id)", forType: .string)
        reportTransient(L("ui.msg.device_copied", "Device ID copied: /dev/%@", v.id), lifetime: 5)
    }

    func openInTerminal(_ v: Volume) {
        guard !isEjecting(v) else {
            report(L("ui.msg.ejection_in_progress", "Ejection is in progress for this drive."), error: true)
            return
        }
        if let advice = v.connectionAdvice {
            report(advice, error: true)
            return
        }
        let terminalURL = PreferredTerminal.resolveURL(for: preferredTerminalBundleID)
        DispatchQueue.global(qos: .userInitiated).async {
            let n = sameVolume(v)
            DispatchQueue.main.async {
                guard let n, n.mounted else {
                    self.report(L("ui.msg.volume_unmounted", "Volume is no longer mounted."), error: true)
                    return
                }
                if let advice = n.connectionAdvice {
                    self.report(advice, error: true)
                    return
                }
                NSWorkspace.shared.open(
                    [URL(fileURLWithPath: n.mount, isDirectory: true)],
                    withApplicationAt: terminalURL,
                    configuration: NSWorkspace.OpenConfiguration()
                ) { _, error in
                    if let error {
                        DispatchQueue.main.async {
                            self.report(L("ui.msg.terminal_error", "Terminal: %@", error.localizedDescription), error: true)
                        }
                    }
                }
            }
        }
    }

    func pruneUndoJournals(completion: ((Reply) -> Void)? = nil) {
        operation(
            L("ui.msg.pruning_undo", "Cleaning old NTFS undo journals…"),
            whole: nil,
            work: { pruneNTFSUndoJournals() },
            completed: { reply in
                completion?(reply)
            }
        )
    }

    static func readGuardLogTail(
        path: String = "/Library/Logs/MountBridge/guard.log",
        maxBytes: Int = 8192
    ) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }
        guard let endOffset = try? handle.seekToEnd(), endOffset > 0 else {
            return nil
        }
        let startOffset = endOffset > UInt64(maxBytes) ? endOffset - UInt64(maxBytes) : 0
        do {
            try handle.seek(toOffset: startOffset)
            guard let data = try handle.read(upToCount: maxBytes), !data.isEmpty else {
                return nil
            }
            return decodeUTF8Tail(data)
        } catch {
            return nil
        }
    }

    private func buildDiagnosticsHeaderAndEvents() -> String {
        var lines: [String] = []
        lines.append("=== MountBridge \(AppIdentity.displayVersion) Diagnostics ===")
        lines.append("date: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("language: \(L10n.resolvedLanguageCode) (override=\(appLanguage.rawValue))")
        lines.append("login_enabled: \(loginEnabled)  login_status: \(login)")
        lines.append("automount: \(auto)  closeBlockers: \(closeBlockers)  ejectOnSleep: \(ejectOnSleep)  cleanJunkBeforeEject: \(cleanJunkBeforeEject)")
        lines.append("global_hotkey: \(globalEjectHotKey.rawValue)  menubar_count: \(showMenuBarDriveCount)  excluded_count: \(excludedFromEjectAllIDs.count)")
        lines.append("ntfs_cache_mode: \(effectiveNTFSCacheMode.rawValue)  terminal: \(preferredTerminalBundleID)")
        lines.append("ntfs_ready: \(ntfsReady)  ntfs_configured: \(ntfsConfigured)  ntfs_permission_required: \(ntfsPermissionRequired)  ntfs_update: \(ntfsUpdateAvailable)")
        lines.append("ntfs_backend: \(ntfsBackendKind) (local_bridge=\(usesLocalBridge))")
        lines.append("ntfs_formatter_available: \(bundledFormatPaths() != nil)")
        lines.append("ntfs_status: \(ntfsStatus)")
        lines.append("")
        lines.append("--- External Volumes (\(volumes.count)) ---")
        for v in volumes {
            let cap = v.totalCapacity.map {
                "\(ByteCountFormatter.string(fromByteCount: v.availableSpace ?? 0, countStyle: .decimal)) free / \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal))"
            } ?? "n/a"
            lines.append("• \(v.whole) / \(v.id) | name=\(v.name) | media=\(v.mediaName) | fs=\(v.label) | scheme=\(v.schemeLabel) | access=\(v.accessLabel) | cap=\(cap)")
        }
        lines.append("")
        lines.append("--- Recent Events (\(events.count)) ---")
        lines.append(contentsOf: events)
        return lines.joined(separator: "\n")
    }

    func buildSanitizedDiagnostics() -> String {
        var text = buildDiagnosticsHeaderAndEvents()
        if let tail = Self.readGuardLogTail() {
            text += "\n\n--- guard.log tail ---\n" + tail
        }
        return text + "\n"
    }

    func copyDiagnostics(completion: (() -> Void)? = nil) {
        let baseText = buildDiagnosticsHeaderAndEvents()
        DispatchQueue.global(qos: .userInitiated).async {
            var text = baseText
            if let tail = Self.readGuardLogTail() {
                text += "\n\n--- guard.log tail ---\n" + tail
            }
            text += "\n"
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self.report(L("ui.msg.diagnostics_copied", "Diagnostics copied to clipboard (no personal file names included)."))
                completion?()
            }
        }
    }

    func exportDiagnostics() {
        let text = buildSanitizedDiagnostics()
        let panel = NSSavePanel()
        panel.title = L("ui.msg.diagnostics_panel_title", "Save MountBridge Diagnostics Report")
        let stamp = Date().formatted(.iso8601.year().month().day().timeSeparator(.omitted))
        panel.nameFieldStringValue = "MountBridge-diagnostics-\(stamp).txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            report(L("ui.msg.diagnostics_saved", "Diagnostics report saved: %@", url.lastPathComponent))
        } catch {
            report(L("ui.msg.diagnostics_save_failed", "Failed to save diagnostics: %@", error.localizedDescription), error: true)
        }
    }

    func setupNTFS(quietUI: Bool = true, completion: ((Reply) -> Void)? = nil) {
        guard !busy, !maintenanceRunning, !formattingRunning, !hasActiveEjections, busyWholes.isEmpty else {
            let failure = Reply(ok: false, message: L("ntfs.service.busy", "NTFS service busy"), code: ReplyCode.busy)
            report(failure.message, error: true)
            completion?(failure)
            return
        }
        if !AppIdentity.isDeveloperIDSigned && !OnboardingEnvironmentSnapshot.detectRunningFromApplications() {
            let locMsg = L("onboarding.step2.move_apps_desc", "Move MountBridge to the Applications folder and reopen it so the background service can connect securely.")
            report(locMsg, error: true)
            completion?(Reply(ok: false, message: locMsg, code: ReplyCode.permissionRequired))
            return
        }
        guard let installer = Bundle.main.url(forResource: "install-ntfs", withExtension: "sh") else {
            let missingMsg = L("ui.msg.ntfs_installer_missing", "NTFS installer script not found.")
            report(missingMsg, error: true)
            completion?(Reply(ok: false, message: missingMsg))
            return
        }
        operation(
            L("ui.msg.ntfs_setting_up", "Setting up NTFS service. macOS may prompt for your administrator password…"),
            whole: nil,
            work: {
                let active = ntfsSetupBlockers(mountedFilesystems())
                if !active.isEmpty {
                    return Reply(ok: false, message: ntfsSetupBlockedMessage(active), code: ReplyCode.busy)
                }
                let script = quietUI
                    ? "on run argv\n do shell script (\"/bin/bash \" & quoted form of (item 1 of argv) & \" --quiet-ui\") with administrator privileges\nend run"
                    : "on run argv\n do shell script (\"/bin/bash \" & quoted form of (item 1 of argv)) with administrator privileges\nend run"
                let result = run("/usr/bin/osascript", ["-e", script, "--", installer.path], timeout: 300)
                if result.code != 0, !result.timedOut {
                    let paths = ntfsSetupBlockers(mountedFilesystems())
                    if !paths.isEmpty {
                        return Reply(ok: false, message: ntfsSetupBlockedMessage(paths), code: ReplyCode.busy)
                    }
                    if result.text.contains("finishing disk operations") {
                        return Reply(ok: false, message: L("ntfs.service.busy", "NTFS service busy"), code: ReplyCode.busy)
                    }
                    if result.text.contains("(-128)") {
                        return Reply(
                            ok: false,
                            message: L("ui.msg.ntfs_setup_cancelled", "NTFS service setup was cancelled."),
                            code: ReplyCode.cancelled
                        )
                    }
                }
                let status = ntfsServiceStatus()
                if result.code != 0 {
                    return Reply(ok: false, message: explain(result), uncertain: result.timedOut)
                }
                return status
            },
            done: {
                self.checkNTFSUpdate()
                self.refresh(userInitiated: false)
            },
            completed: { reply in
                completion?(reply)
            }
        )
    }

    /// Service tools bundled with this app that differ from the installed service.
    func checkNTFSUpdate() {
        worker.async {
            if HelperServiceManager.status() == .enabled {
                DispatchQueue.main.async { self.ntfsUpdateAvailable = false }
                return
            }
            let names = [
                "MountBridge NTFS.app/Contents/MacOS/MountBridgeHelper",
                "bin/ntfs-preflight", "bin/ntfs-replay", "bin/ntfs-undo",
                "bin/mkntfs", "bin/mb-nfs", "bin/ntfs-3g-nfs", "bin/ntfs-3g-nfs.bin",
                "bin/mb-foreground", "bin/mb-guard", "lib/libmbcache.dylib",
            ]
            let available = names.contains { name in
                guard let data = Bundle.main.resourceURL.flatMap({ try? Data(contentsOf: $0.appendingPathComponent("NTFSPayload/" + name)) }) else {
                    return false
                }
                return data != (try? Data(contentsOf: URL(fileURLWithPath: helperDirectory + "/" + name)))
            }
            DispatchQueue.main.async { self.ntfsUpdateAvailable = available }
        }
    }

    func utility() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app"))
    }
}

// MARK: - Accessibility & Visual Helpers

func displayFilesystemLabel(_ v: Volume) -> String {
    if v.fs.uppercased() == "EXFAT" {
        return "exFAT"
    }
    return v.label
}

func driveHardwareSymbol(for v: Volume) -> String {
    if v.locked {
        return "lock.fill"
    }
    if v.unpartitionedPlaceholder || !v.supported || (v.mounted && (v.readOnly || !v.accessKnown)) {
        return "externaldrive.badge.exclamationmark"
    }
    let hint = "\(v.mediaName) \(v.name)".lowercased()
    if hint.contains("sd card")
        || hint.contains("sdcard")
        || hint.contains("card reader")
        || hint.contains("camera card")
        || hint.contains("microsd")
        || hint.range(of: "\\bsd\\b|\\bsdxc\\b|\\bsdhc\\b|\\bmmc\\b", options: .regularExpression) != nil {
        return "sdcard.fill"
    }
    if hint.contains("nvme")
        || hint.contains("ssd")
        || hint.contains("solid state")
        || hint.contains("solid-state") {
        return "internaldrive.fill"
    }
    return "externaldrive.fill"
}

func volumeCardIconStyle(_ v: Volume, healthKind: HealthKind?) -> (symbol: String, tint: Color) {
    if v.locked {
        return ("lock.fill", .orange)
    }
    if healthKind == .hardwareRisk {
        return ("externaldrive.badge.exclamationmark", .red)
    }
    if healthKind == .needsRepair || v.hasConnectionIssue {
        return ("externaldrive.badge.exclamationmark", .orange)
    }
    if v.unpartitionedPlaceholder || !v.supported {
        return ("externaldrive.badge.exclamationmark", .orange)
    }
    if !v.mounted {
        return ("externaldrive", .secondary)
    }
    if v.readOnly || !v.accessKnown {
        return ("externaldrive.badge.exclamationmark", .orange)
    }
    return (driveHardwareSymbol(for: v), .teal)
}

private func accessCapsuleStyle(_ v: Volume) -> (color: Color, icon: String) {
    if v.hasLegacyExport || v.hasConnectionIssue { return (.orange, "exclamationmark.circle") }
    if v.locked { return (.orange, "lock.fill") }
    if !v.mounted { return (.secondary, "circle.dashed") }
    if !v.accessKnown { return (.orange, "clock") }
    if v.readOnly { return (.orange, "eye.fill") }
    return (.teal, "checkmark.circle.fill")
}

private func usageBarGradient(_ fraction: Double) -> LinearGradient {
    if fraction > 0.92 {
        return LinearGradient(
            colors: [Color.red, Color.pink.opacity(0.92)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
    if fraction > 0.82 {
        return LinearGradient(
            colors: [Color.orange, Color.yellow.opacity(0.92)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
    return LinearGradient(
        colors: [Color.teal, Color.cyan],
        startPoint: .leading,
        endPoint: .trailing
    )
}

private func popoverFormatBadge(for v: Volume) -> (text: String, color: Color) {
    let fsLabel = displayFilesystemLabel(v)
    if v.hasLegacyExport || v.hasConnectionIssue { return (v.accessLabel, .orange) }
    if v.locked {
        return ("\(fsLabel) · \(L("access.locked", "Locked"))", .orange)
    }
    if !v.mounted {
        return ("\(fsLabel) · \(L("access.unmounted", "Not Mounted"))", .secondary)
    }
    if v.ntfs {
        if !v.accessKnown {
            return ("NTFS", .orange)
        }
        return v.readOnly ? ("NTFS RO", .orange) : ("NTFS R/W", .teal)
    }
    if !v.accessKnown || v.readOnly {
        return ("\(fsLabel) RO", .orange)
    }
    return (fsLabel, .teal)
}

private func loadDroppedFileURLs(from providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) -> Bool {
    let fileTypeID = UTType.fileURL.identifier
    let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(fileTypeID) }
    guard !matching.isEmpty else { return false }

    let lock = NSLock()
    var urls: [URL] = []
    let group = DispatchGroup()
    for provider in matching {
        group.enter()
        provider.loadItem(forTypeIdentifier: fileTypeID, options: nil) { item, _ in
            defer { group.leave() }
            var resolved: URL?
            if let url = item as? URL {
                resolved = url
            } else if let data = item as? Data {
                resolved = URL(dataRepresentation: data, relativeTo: nil)
            } else if let str = item as? String {
                resolved = URL(string: str)
            }
            if let resolved, resolved.isFileURL {
                lock.lock()
                urls.append(resolved)
                lock.unlock()
            }
        }
    }
    group.notify(queue: .main) {
        completion(urls)
    }
    return true
}

private struct PinnedBadgeView: View {
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "pin.fill")
                .font(.system(size: compact ? 8 : 9, weight: .semibold))
                .accessibilityHidden(true)
            Text(L("menu.excluded_badge", "Pinned"))
                .font(.system(size: compact ? 9.5 : 10, weight: .semibold))
        }
        .foregroundStyle(Color.orange)
        .padding(.horizontal, compact ? 6 : 7)
        .padding(.vertical, compact ? 2.5 : 3.5)
        .background(Color.orange.opacity(0.13), in: Capsule())
        .overlay(
            Capsule().stroke(Color.orange.opacity(0.24), lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
    }
}

private struct DropOverlayView: View {
    var compact: Bool = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous)
                .fill(Color.teal.opacity(0.14))
            RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous)
                .strokeBorder(
                    Color.teal.opacity(0.85),
                    style: StrokeStyle(lineWidth: 2, dash: [8, 5])
                )
            VStack(spacing: compact ? 8 : 10) {
                Image(systemName: "eject.circle.fill")
                    .font(.system(size: compact ? 30 : 40, weight: .semibold))
                    .foregroundStyle(.teal)
                    .accessibilityHidden(true)
                Text(L("menubar.drop_hint", "Drop a drive or folder here to safely eject"))
                    .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
        }
        .padding(compact ? 10 : 14)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

private struct DriveCardContainer<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    let isSelected: Bool
    let onSelect: (() -> Void)?
    let content: Content

    init(
        isSelected: Bool = false,
        onSelect: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.isSelected = isSelected
        self.onSelect = onSelect
        self.content = content()
    }

    var body: some View {
        content
            .padding(14)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                    if isSelected {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(Color.teal.opacity(colorScheme == .light ? 0.04 : 0.05))
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isSelected ? 0.24 : 0.16),
                                Color.white.opacity(0.03),
                                Color.clear,
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? Color.teal.opacity(colorScheme == .light ? 0.78 : 0.82)
                            : (isHovered ? Color.teal.opacity(0.36) : Color.primary.opacity(0.09)),
                        lineWidth: isSelected ? 1.5 : 1
                    )
                    .allowsHitTesting(false)
            )
            .shadow(
                color: Color.black.opacity(isSelected ? 0.10 : (isHovered ? 0.08 : 0.04)),
                radius: isSelected ? 6 : 3,
                x: 0,
                y: 1.5
            )
            .animation(.easeOut(duration: 0.14), value: isHovered)
            .animation(.easeOut(duration: 0.14), value: isSelected)
            .onHover { hovering in
                isHovered = hovering
            }
            .simultaneousGesture(
                TapGesture(count: 1).onEnded {
                    onSelect?()
                }
            )
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct EjectBlockerSectionView: View {
    @ObservedObject var model: Model
    let card: EjectCard
    let compact: Bool

    private var gentleTargets: [BlockingProcess] {
        card.blockers.filter(\.canGentleStop)
    }

    private var forceTargets: [BlockingProcess] {
        card.blockers.filter(\.canForceStop)
    }

    private var hasFinderOnly: Bool {
        !card.blockers.isEmpty
            && gentleTargets.isEmpty
            && card.blockers.contains(where: { $0.bundleID?.lowercased() == "com.apple.finder" || $0.name.lowercased() == "finder" })
    }

    private var hasSystemDaemonOnly: Bool {
        !card.blockers.isEmpty
            && gentleTargets.isEmpty
            && card.blockers.contains(where: { $0.category == .systemDaemon })
    }

    private func badgeInfo(for proc: BlockingProcess) -> (text: String, tint: Color) {
        if proc.isWriting {
            return (L("eject.blocker.badge.writing", "Writing"), .red)
        }
        switch proc.category {
        case .systemDaemon:
            return (L("eject.blocker.badge.system", "macOS System"), .secondary)
        case .protected:
            return (L("eject.blocker.badge.protected", "Protected"), .secondary)
        case .systemHelper, .background, .regularApp:
            if proc.isCWDOnly {
                return (L("eject.blocker.badge.folder", "Folder open"), .orange)
            }
            return (L("eject.blocker.badge.reading", "Reading"), .teal)
        }
    }

    var body: some View {
        let visibleLimit = compact ? 4 : 6
        let visibleBlockers = Array(card.blockers.prefix(visibleLimit))
        let overflowCount = max(0, card.blockers.count - visibleBlockers.count)

        VStack(alignment: .leading, spacing: compact ? 5 : 7) {
            if !visibleBlockers.isEmpty {
                VStack(alignment: .leading, spacing: compact ? 3 : 4) {
                    ForEach(visibleBlockers) { proc in
                        let badge = badgeInfo(for: proc)
                        HStack(spacing: 6) {
                            Image(systemName: proc.isWriting ? "pencil.circle.fill" : (proc.category == .protected ? "lock.fill" : "app.fill"))
                                .font(.system(size: compact ? 9.5 : 10.5))
                                .foregroundStyle(proc.isWriting ? Color.red : Color.secondary)
                                .accessibilityHidden(true)
                            Text(verbatim: "\(proc.name) (PID \(proc.pid))")
                                .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(badge.text)
                                .font(.system(size: compact ? 9 : 10, weight: .semibold))
                                .foregroundStyle(badge.tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(badge.tint.opacity(0.12), in: Capsule())
                        }
                    }
                    if overflowCount > 0 {
                        Text(L("eject.blocker.more_count", "+%d more", overflowCount))
                            .font(.system(size: compact ? 9.5 : 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, compact ? 7 : 9)
                .padding(.vertical, compact ? 5 : 6)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let stopStatus = card.stopStatusMessage, !stopStatus.isEmpty {
                HStack(spacing: 6) {
                    if card.stoppingBlockers {
                        ProgressView().controlSize(.mini)
                    }
                    Text(stopStatus)
                        .font(.system(size: compact ? 10 : 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if card.confirmingForceStop && !forceTargets.isEmpty {
                VStack(alignment: .leading, spacing: compact ? 5 : 7) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: compact ? 11 : 12))
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L("eject.force_stop.title", "Stop these non-writing processes now?"))
                                .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(L("eject.force_stop.body", "Unsaved work in these apps may be lost. Unverified processes are skipped. Wait for MountBridge to confirm normal ejection before unplugging."))
                                .font(.system(size: compact ? 10 : 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(forceTargets.map(\.name).joined(separator: ", "))
                                .font(.system(size: compact ? 10 : 11, weight: .medium))
                                .lineLimit(3)
                        }
                    }

                    HStack(spacing: 6) {
                        Button(L("ui.button.cancel", "Cancel")) {
                            model.cancelForceStopConfirmation(for: card.whole)
                        }
                        .controlSize(compact ? .mini : .small)

                        Button(L("ui.button.force_stop_confirm", "Force Stop & Eject")) {
                            model.stopEjectionBlockers(for: card.whole, force: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(compact ? .mini : .small)
                        .disabled(card.stoppingBlockers)
                    }
                }
                .padding(compact ? 7 : 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
                )
            } else if !gentleTargets.isEmpty || !forceTargets.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        blockerActionButtons
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        blockerActionButtons
                    }
                }
                .disabled(card.stoppingBlockers)
            } else if hasFinderOnly {
                Text(L("eject.blocker.hint.finder", "Close Finder windows showing this drive to release it."))
                    .font(.system(size: compact ? 10 : 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if hasSystemDaemonOnly {
                Text(L("eject.blocker.hint.spotlight", "macOS indexing (Spotlight) is using this drive. Waiting for it to finish safely…"))
                    .font(.system(size: compact ? 10 : 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var blockerActionButtons: some View {
        if !gentleTargets.isEmpty {
            Button(L("ui.button.quit_and_eject", "Quit & Eject")) {
                model.stopEjectionBlockers(for: card.whole, force: false)
            }
            .buttonStyle(.borderedProminent)
            .tint(.teal)
            .controlSize(compact ? .mini : .small)
            .fixedSize()
        }
        if !forceTargets.isEmpty {
            Button(L("ui.button.force_stop_eject", "Eject Now…")) {
                model.requestForceStopConfirmation(for: card.whole)
            }
            .controlSize(compact ? .mini : .small)
            .fixedSize()
        }
    }
}

private struct FooterLinkButton: View {
    let title: String
    let systemImage: String?
    let muted: Bool
    let action: () -> Void
    @State private var isHovered = false

    init(title: String, systemImage: String? = nil, muted: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.muted = muted
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isHovered ? Color.teal : Color.secondary)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: muted ? .regular : .medium))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? .primary : (muted ? .secondary : .secondary))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(
                Capsule()
                    .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct PopoverIconActionButton: View {
    let systemImage: String
    let tint: Color
    let prominent: Bool
    let helpText: String
    let accessibilityText: String
    let disabled: Bool
    let spinning: Bool
    let action: () -> Void
    @State private var isHovered = false

    init(
        systemImage: String,
        tint: Color = .primary,
        prominent: Bool = false,
        helpText: String,
        accessibilityText: String,
        disabled: Bool = false,
        spinning: Bool = false,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.tint = tint
        self.prominent = prominent
        self.helpText = helpText
        self.accessibilityText = accessibilityText
        self.disabled = disabled
        self.spinning = spinning
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        prominent
                            ? tint.opacity(isHovered ? 0.24 : 0.16)
                            : (isHovered ? Color.primary.opacity(0.10) : Color.primary.opacity(0.05))
                    )
                if spinning {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(prominent ? tint : (isHovered ? .primary : .secondary))
                }
            }
            .frame(width: 26, height: 24)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled && !spinning ? 0.42 : 1)
        .help(helpText)
        .accessibilityLabel(accessibilityText)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct PopoverTogglePill: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let systemImage: String
    let isOn: Bool
    let helpText: String
    let action: () -> Void
    @State private var isHovered = false

    private var adaptiveTealText: Color {
        colorScheme == .light ? Color(red: 0.0, green: 0.47, blue: 0.53) : Color.teal
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isOn ? adaptiveTealText : Color.secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 10.5, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn ? .primary : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Circle()
                    .fill(isOn ? adaptiveTealText : Color.secondary.opacity(0.32))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isOn
                            ? adaptiveTealText.opacity(isHovered ? 0.17 : (colorScheme == .light ? 0.11 : 0.12))
                            : Color.primary.opacity(isHovered ? 0.07 : 0.04)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isOn
                            ? adaptiveTealText.opacity(colorScheme == .light ? 0.42 : 0.38)
                            : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
        .accessibilityValue(isOn ? L("ui.login.enabled", "Enabled") : L("ui.login.disabled", "Off"))
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Rich Menu Bar Popover View

struct MenuBarPopoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: Model
    var onOpenMainWindow: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    var onOpenMaintenance: (Volume) -> Void = { _ in }
    var onOpenFormat: (String) -> Void = { _ in }
    var onDismissPopover: () -> Void = {}
    var onQuit: () -> Void = {}
    @State private var isDropTargeted = false

    static let popoverWidth: CGFloat = 404
    static let maxPopoverHeight: CGFloat = 520

    private var mountedCount: Int {
        model.volumes.filter(\.mounted).count
    }

    private var adaptiveTealText: Color {
        colorScheme == .light ? Color(red: 0.0, green: 0.47, blue: 0.53) : Color.teal
    }

    private var adaptiveOrangeText: Color {
        colorScheme == .light ? Color(red: 0.72, green: 0.36, blue: 0.0) : Color.orange
    }

    var body: some View {
        let _ = model.languageVersion
        VStack(spacing: 0) {
            // Sleek Popover Header
            HStack(spacing: 9) {
                AppBrandIconView(size: 26)

                HStack(spacing: 6) {
                    Text("MountBridge")
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)

                    Text("\(mountedCount)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(mountedCount > 0 ? adaptiveTealText : Color.secondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(mountedCount > 0 ? Color.teal.opacity(0.14) : Color.primary.opacity(0.07))
                        )
                        .accessibilityLabel(L("menubar.tooltip_count", "MountBridge · %d external drive(s) mounted", mountedCount))
                }

                Spacer(minLength: 4)

                HStack(spacing: 5) {
                    if !model.diskGroups.isEmpty {
                        Button {
                            model.ejectAll()
                        } label: {
                            Label(L("ui.button.eject_all", "Eject All"), systemImage: "eject.fill")
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!model.hasEjectableDrives)
                        .help(L("ui.help.eject_all", "Safely eject all external drives (⌘⇧E)"))
                        .accessibilityLabel(L("ui.a11y.eject_all", "Eject all external drives"))
                    }

                    Button {
                        model.refresh(userInitiated: true)
                    } label: {
                        ZStack {
                            Image(systemName: "arrow.clockwise")
                                .opacity(model.refreshing ? 0 : 1)
                            if model.refreshing {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.85)
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.globalBusy || model.refreshing)
                    .help(L("ui.help.refresh", "Refresh connected drives (⌘R)"))
                    .accessibilityLabel(L("ui.a11y.refresh", "Refresh connected drives"))

                    Button {
                        onDismissPopover()
                        onOpenMainWindow()
                    } label: {
                        Image(systemName: "macwindow")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L("ui.menu.open_app", "Open MountBridge"))
                    .accessibilityLabel(L("ui.menu.open_app", "Open MountBridge"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(.ultraThinMaterial)

            Divider().opacity(0.75)

            // Drives List or Calm Empty State
            if model.volumes.isEmpty && model.ejections.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(L("ui.status.no_drives_hint", "No external drives connected."))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(L("menubar.drop_hint", "Drop a drive or folder here to safely eject"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 18)
                .padding(.vertical, 26)
            } else if model.volumes.count <= 3 && model.ejections.isEmpty {
                VStack(spacing: 8) {
                    ForEach(model.volumes) { volume in
                        popoverDriveCard(volume)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.ejections.values.sorted { $0.whole < $1.whole }) { card in
                            popoverEjectionCard(card)
                        }
                        ForEach(model.volumes) { volume in
                            popoverDriveCard(volume)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .frame(maxHeight: 360)
            }

            Divider().opacity(0.75)

            // Compact Bottom Strip: Quick Toggle Pills + Utility Links
            VStack(spacing: 8) {
                HStack(spacing: 7) {
                    PopoverTogglePill(
                        title: L("menubar.pill.eject_sleep", "Eject on Sleep"),
                        systemImage: model.ejectOnSleep ? "moon.zzz.fill" : "moon.zzz",
                        isOn: model.ejectOnSleep,
                        helpText: L("settings.ejection.sleep_toggle", "Auto-eject external drives when Mac sleeps and remount on wake")
                    ) {
                        model.ejectOnSleep.toggle()
                    }

                    PopoverTogglePill(
                        title: L("menubar.pill.clean_metadata", "Clean .DS_Store"),
                        systemImage: "sparkles",
                        isOn: model.cleanJunkBeforeEject,
                        helpText: L("ui.settings.clean_mac_junk", "Clean macOS metadata (.DS_Store, ._*) before ejecting")
                    ) {
                        model.cleanJunkBeforeEject.toggle()
                    }
                }
                .padding(.horizontal, 12)

                HStack(spacing: 4) {
                    FooterLinkButton(
                        title: L("ui.menu.settings", "Settings…"),
                        systemImage: "gearshape"
                    ) {
                        onDismissPopover()
                        onOpenSettings()
                    }

                    FooterLinkButton(
                        title: L("ui.button.disk_utility", "Disk Utility"),
                        systemImage: "internaldrive"
                    ) {
                        onDismissPopover()
                        model.utility()
                    }

                    Spacer(minLength: 4)

                    FooterLinkButton(
                        title: L("ui.menu.quit", "Quit MountBridge"),
                        systemImage: "power"
                    ) {
                        onDismissPopover()
                        onQuit()
                    }
                    .disabled(model.hasUninterruptibleOperation)
                    .opacity(model.hasUninterruptibleOperation ? 0.45 : 1)
                    .help(
                        model.hasUninterruptibleOperation
                            ? L("ui.menu.quit_unavailable", "Quit Unavailable During Active Operation")
                            : L("ui.menu.quit", "Quit MountBridge")
                    )
                }
                .padding(.horizontal, 6)
            }
            .padding(.vertical, 9)
            .background(.ultraThinMaterial)
        }
        .frame(width: Self.popoverWidth)
        .frame(maxHeight: Self.maxPopoverHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay {
            if isDropTargeted {
                DropOverlayView(compact: true)
            }
        }
        .animation(.easeOut(duration: 0.14), value: isDropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            loadDroppedFileURLs(from: providers) { urls in
                _ = model.ejectDroppedURLs(urls)
            }
        }
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
    }

    @ViewBuilder
    private func popoverEjectionCard(_ card: EjectCard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if card.running {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: card.warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(card.warning ? Color.orange : Color.teal)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(card.name) · \(card.whole)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    Text(card.message)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if card.running {
                    Button(L("ui.button.cancel_wait", "Cancel Wait")) {
                        model.cancelEjection(card.whole)
                    }
                    .controlSize(.mini)
                } else {
                    Button(L("ui.button.dismiss", "Dismiss")) {
                        model.ejections.removeValue(forKey: card.whole)
                    }
                    .controlSize(.mini)
                }
            }

            if card.running && (!card.blockers.isEmpty || card.stoppingBlockers) {
                EjectBlockerSectionView(model: model, card: card, compact: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            (card.warning ? Color.orange : Color.teal).opacity(0.09),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder((card.warning ? Color.orange : Color.teal).opacity(0.22), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func popoverDriveCard(_ v: Volume) -> some View {
        let diskBusy = model.isDiskBusy(v.whole)
        let driveBlocked = diskBusy || model.legacyBlocksDrive(v.whole)
        let ejecting = model.isEjecting(v)
        let cardIcon = volumeCardIconStyle(v, healthKind: model.healthReports[v.identity]?.kind)
        let badge = popoverFormatBadge(for: v)
        let isPinned = model.isWholeExcludedFromEjectAll(v.whole)

        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(cardIcon.tint.opacity(0.13))
                        .frame(width: 30, height: 30)
                    Image(systemName: cardIcon.symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(cardIcon.tint)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(v.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        if isPinned {
                            PinnedBadgeView(compact: true)
                        }
                    }

                    HStack(spacing: 5) {
                        Text(badge.text)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(
                                badge.color == .teal
                                    ? adaptiveTealText
                                    : (badge.color == .orange ? adaptiveOrangeText : Color.secondary)
                            )
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(badge.color.opacity(0.12), in: Capsule())

                        if v.mounted, let avail = v.availableSpace, let total = v.totalCapacity, total > 0 {
                            let availStr = ByteCountFormatter.string(fromByteCount: avail, countStyle: .decimal)
                            let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .decimal)
                            Text(L("ui.storage.free_of", "%@ free of %@", availStr, totalStr))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        } else if v.size > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: v.size, countStyle: .decimal))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 4)
            }

            if v.mounted, let fraction = v.usageFraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(usageBarGradient(fraction))
                            .frame(width: max(5, geo.size.width * fraction))
                    }
                }
                .frame(height: 4)
            }

            HStack(spacing: 5) {
                if v.mounted {
                    PopoverIconActionButton(
                        systemImage: "folder",
                        helpText: L("ui.button.open", "Open"),
                        accessibilityText: L("menu.open_named", "Open “%@”", v.name),
                        disabled: diskBusy || v.hasConnectionIssue
                    ) {
                        onDismissPopover()
                        model.open(v)
                    }

                    PopoverIconActionButton(
                        systemImage: "terminal",
                        helpText: L("ui.menu.open_terminal", "Open in Terminal"),
                        accessibilityText: L("ui.menu.open_terminal", "Open in Terminal"),
                        disabled: diskBusy || v.hasConnectionIssue
                    ) {
                        onDismissPopover()
                        model.openInTerminal(v)
                    }
                }

                if !v.mounted && v.canMount {
                    PopoverIconActionButton(
                        systemImage: "externaldrive.badge.plus",
                        tint: .teal,
                        prominent: true,
                        helpText: L("ui.button.mount", "Mount"),
                        accessibilityText: L("ui.button.mount", "Mount"),
                        disabled: diskBusy
                    ) {
                        model.mount(v, readOnly: false)
                    }
                } else if v.ntfs && !v.hasLegacyExport && v.mounted && v.readOnly && model.ntfsReady {
                    PopoverIconActionButton(
                        systemImage: "pencil.circle.fill",
                        tint: .teal,
                        prominent: true,
                        helpText: L("ui.button.enable_write", "Enable Write"),
                        accessibilityText: L("ui.button.enable_write", "Enable Write"),
                        disabled: diskBusy
                    ) {
                        model.mount(v, readOnly: false)
                    }
                } else if v.locked {
                    PopoverIconActionButton(
                        systemImage: "lock.open",
                        tint: .orange,
                        prominent: true,
                        helpText: L("ui.button.unlock", "Unlock…"),
                        accessibilityText: L("ui.button.unlock", "Unlock…"),
                        disabled: diskBusy
                    ) {
                        onDismissPopover()
                        model.utility()
                    }
                }

                if !v.unpartitionedPlaceholder {
                    PopoverIconActionButton(
                        systemImage: model.maintenancePresentation(v).symbol,
                        helpText: model.maintenancePresentation(v).button,
                        accessibilityText: model.maintenancePresentation(v).button,
                        disabled: diskBusy
                    ) {
                        onDismissPopover()
                        onOpenMaintenance(v)
                    }
                }

                Spacer(minLength: 4)

                PopoverIconActionButton(
                    systemImage: "eject.fill",
                    tint: .teal,
                    prominent: ejecting,
                    helpText: L("ui.help.eject", "Safely eject all partitions on %@", v.whole),
                    accessibilityText: L("menu.eject_named", "Eject “%@”", v.name),
                    disabled: driveBlocked,
                    spinning: ejecting || model.busyWholes.contains(v.whole)
                ) {
                    model.eject(v)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9.5)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.14), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .contextMenu {
            if v.mounted {
                Button {
                    onDismissPopover()
                    model.open(v)
                } label: {
                    Label(L("ui.button.open", "Open"), systemImage: "folder")
                }
                .disabled(diskBusy || v.hasConnectionIssue)

                Button {
                    onDismissPopover()
                    model.openInTerminal(v)
                } label: {
                    Label(L("ui.menu.open_terminal", "Open in Terminal"), systemImage: "terminal")
                }
                .disabled(diskBusy || v.hasConnectionIssue)

                Button {
                    model.copyPath(v)
                } label: {
                    Label(L("ui.menu.copy_path", "Copy Mount Path"), systemImage: "doc.on.doc")
                }
                .disabled(diskBusy)

                Divider()
            }

            Button {
                model.toggleExcludeWholeFromEjectAll(v.whole)
            } label: {
                Label(
                    L("menu.exclude_eject_all", "Exclude from Eject All"),
                    systemImage: isPinned ? "checkmark" : "pin"
                )
            }

            Divider()

            Button {
                onDismissPopover()
                onOpenFormat(v.whole)
            } label: {
                Label(L("ui.menu.format_disk", "Format Disk %@…", v.whole), systemImage: "externaldrive.badge.plus")
            }
            .disabled(driveBlocked)

            Button {
                model.eject(v)
            } label: {
                Label(L("ui.button.eject", "Eject Drive"), systemImage: "eject.fill")
            }
            .disabled(driveBlocked)
        }
    }
}

// MARK: - Main View

private extension Model {
    // Both actions affect every partition. Keep inspection and access to
    // independent siblings available when one volume belongs to DiskPilot.
    func legacyBlocksDrive(_ whole: String) -> Bool {
        volumes.contains { $0.whole == whole && $0.hasLegacyExport }
    }
}

enum MainActiveSheet: Identifiable {
    case maintenance(Volume)
    case format(FormatSheetID)
    case onboarding
    case settings
    case help
    case about
    case ntfs
    case log

    var id: String {
        switch self {
        case .maintenance(let v): return "maintenance-\(v.identity)"
        case .format(let f): return "format-\(f.id)"
        case .onboarding: return "onboarding"
        case .settings: return "settings"
        case .help: return "help"
        case .about: return "about"
        case .ntfs: return "ntfs"
        case .log: return "log"
        }
    }

    var isProtectedWorkflow: Bool {
        switch self {
        case .maintenance, .format: return true
        default: return false
        }
    }
}

struct MainView: View {
    @ObservedObject var model: Model
    var onOpenSettings: (() -> Void)? = nil
    var onOpenHelp: (() -> Void)? = nil
    var onOpenAbout: (() -> Void)? = nil
    var hasUnifiedTitlebarInset: Bool = false
    @State var activeSheet: MainActiveSheet? = nil
    @State private var pendingSheet: MainActiveSheet? = nil
    @State private var isDropTargeted = false

    static func shouldShowStatusBanner(
        message: String,
        warning: Bool,
        initialized: Bool,
        busy: Bool,
        refreshing: Bool
    ) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if warning || busy || !initialized {
            return true
        }
        let idleMessages: Set<String> = [
            L("ui.status.drives_ready", "External drives ready."),
            L("ui.status.connect_drive", "Connect an external drive or USB storage device"),
            L("ui.status.no_drives_hint", "No external drives connected."),
            "External drives detected. Open files or safely eject anytime.",
        ]
        return !idleMessages.contains(trimmed)
    }

    private func cardSubtitle(_ v: Volume, includeWhole: Bool = true) -> String {
        var parts = [displayFilesystemLabel(v)]
        if includeWhole && !v.schemeLabel.isEmpty { parts.append(v.schemeLabel) }
        parts.append(ByteCountFormatter.string(fromByteCount: v.size, countStyle: .decimal))
        if includeWhole && !v.mediaName.isEmpty && v.mediaName.lowercased() != v.name.lowercased() {
            parts.append(v.mediaName)
        }
        parts.append(includeWhole ? v.whole : v.id)
        return parts.joined(separator: "  ·  ")
    }

    private func presentSheet(_ next: MainActiveSheet) {
        if case .format(let item) = next, model.legacyBlocksDrive(item.id) { return }
        if let current = activeSheet {
            if current.id == next.id || current.isProtectedWorkflow {
                return
            }
            pendingSheet = next
            activeSheet = nil
        } else {
            activeSheet = next
        }
    }

    private func triggerSettings() {
        if let onOpenSettings {
            onOpenSettings()
        } else {
            presentSheet(.settings)
        }
    }

    private func triggerHelp() {
        if let onOpenHelp {
            onOpenHelp()
        } else {
            presentSheet(.help)
        }
    }

    private func triggerAbout() {
        if let onOpenAbout {
            onOpenAbout()
        } else {
            presentSheet(.about)
        }
    }

    @ViewBuilder
    private func volumeRow(_ v: Volume, grouped: Bool) -> some View {
        let diskBusy = model.isDiskBusy(v.whole)
        let driveBlocked = diskBusy || model.legacyBlocksDrive(v.whole)
        let style = accessCapsuleStyle(v)
        let cardIcon = volumeCardIconStyle(v, healthKind: model.healthReports[v.identity]?.kind)
        let isPinned = model.isWholeExcludedFromEjectAll(v.whole)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: grouped ? 8 : 10, style: .continuous)
                        .fill(cardIcon.tint.opacity(0.13))
                        .frame(width: grouped ? 30 : 38, height: grouped ? 30 : 38)
                    RoundedRectangle(cornerRadius: grouped ? 8 : 10, style: .continuous)
                        .strokeBorder(cardIcon.tint.opacity(0.20), lineWidth: 0.75)
                        .frame(width: grouped ? 30 : 38, height: grouped ? 30 : 38)
                    Image(systemName: cardIcon.symbol)
                        .font(.system(size: grouped ? 14 : 18, weight: .semibold))
                        .foregroundStyle(cardIcon.tint)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(v.name)
                        .font(.system(size: grouped ? 14 : 15, weight: .semibold))
                        .lineLimit(1)
                    Text(cardSubtitle(v, includeWhole: !grouped))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if !grouped && isPinned {
                        PinnedBadgeView()
                    }

                    if let report = model.healthReports[v.identity], (report.kind == .hardwareRisk || report.kind == .needsRepair) {
                        Button { presentSheet(.maintenance(v)) } label: {
                            Label(
                                report.kind == .hardwareRisk
                                    ? L("ui.badge.hardware_risk", "Hardware Risk")
                                    : L("ui.badge.needs_repair", "Needs Repair"),
                                systemImage: report.kind == .hardwareRisk ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
                            )
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background((report.kind == .hardwareRisk ? Color.red : Color.orange).opacity(0.14), in: Capsule())
                            .foregroundStyle(report.kind == .hardwareRisk ? Color.red : Color.orange)
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 4) {
                        Image(systemName: style.icon)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(style.color)
                            .accessibilityHidden(true)
                        Text(v.accessLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(style.color == .secondary ? .secondary : .primary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(style.color.opacity(0.12), in: Capsule())
                    .accessibilityElement(children: .combine)
                }
            }

            if v.mounted, let total = v.totalCapacity, let avail = v.availableSpace, let fraction = v.usageFraction {
                let availStr = ByteCountFormatter.string(fromByteCount: avail, countStyle: .decimal)
                let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .decimal)
                let usedPct = Int((fraction * 100).rounded())

                VStack(alignment: .leading, spacing: 4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(usageBarGradient(fraction))
                                .frame(width: max(5, geo.size.width * fraction))
                        }
                    }
                    .frame(height: 5.5)

                    HStack {
                        Text(L("ui.storage.free_of", "%@ free of %@", availStr, totalStr))
                        Spacer()
                        Text(L("ui.storage.used_pct", "%d%% used", usedPct))
                    }
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L("ui.a11y.storage_usage", "Storage usage"))
                .accessibilityValue(L("ui.a11y.storage_value", "%@ free of %@, %d%% used", availStr, totalStr, usedPct))
                .frame(height: 24)
            } else if v.mounted {
                // MNT_NOWAIT can omit capacity briefly. Reserve the line without
                // carrying an earlier disk's numbers into the current snapshot.
                Color.clear.frame(height: 24).accessibilityHidden(true)
            }

            if v.hasLegacyExport {
                Text(diskPilotConflictMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if v.unpartitionedPlaceholder {
                Text(L("ui.card.unpartitioned_hint", "No data partitions found. If this is a new or blank drive, choose Format… to create a clean NTFS, exFAT, or APFS volume."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !v.supported {
                Text(L("ui.card.unsupported_hint", "macOS could not recognize a supported filesystem. Linux volumes require a compatible driver or Linux. Your data is untouched; use Format… to convert the drive to NTFS or exFAT."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let advice = v.connectionAdvice {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(advice)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let note = model.recoveryNotes[v.identity] {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(model.failedWriteNotes[v.identity] != nil ? Color.orange : Color.teal)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(note)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        model.dismissRecoveryNote(for: v.identity)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 1)
                    .help(L("ui.button.dismiss", "Dismiss"))
                    .accessibilityLabel(L("ui.button.dismiss", "Dismiss"))
                }
            }

            let hasAccessActions = v.mounted || (!v.mounted && v.canMount) || v.locked
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        volumeAccessActions(v)
                        volumeSecondaryActions(v, grouped: grouped)
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 8)

                    if !grouped {
                        volumeEjectAction(v)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        volumeAccessActions(v)
                        volumeSecondaryActions(v, grouped: grouped)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if !grouped {
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            volumeEjectAction(v)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    if hasAccessActions {
                        HStack(spacing: 8) {
                            volumeAccessActions(v)
                            Spacer(minLength: 0)
                        }
                    }
                    HStack(spacing: 8) {
                        volumeSecondaryActions(v, grouped: grouped)
                        Spacer(minLength: 8)
                        if !grouped {
                            volumeEjectAction(v)
                        }
                    }
                }
            }
            .controlSize(.small)
            .disabled(diskBusy)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.selectedWhole = v.whole
            if v.mounted && !diskBusy && !v.hasConnectionIssue {
                model.open(v)
            }
        }
        .contextMenu {
            if v.mounted {
                Button {
                    model.open(v)
                } label: {
                    Label(L("ui.button.open", "Open"), systemImage: "folder")
                }
                .disabled(diskBusy || v.hasConnectionIssue)

                Button {
                    model.openInTerminal(v)
                } label: {
                    Label(L("ui.menu.open_terminal", "Open in Terminal"), systemImage: "terminal")
                }
                .disabled(diskBusy || v.hasConnectionIssue)

                Button {
                    model.copyPath(v)
                } label: {
                    Label(L("ui.menu.copy_path", "Copy Mount Path"), systemImage: "doc.on.doc")
                }
                .disabled(diskBusy)

                Divider()
            } else if v.canMount {
                Button {
                    model.mount(v, readOnly: false)
                } label: {
                    Label(L("ui.button.mount", "Mount"), systemImage: "externaldrive.badge.plus")
                }
                .disabled(diskBusy)

                Divider()
            }

            if v.ntfs && !v.hasLegacyExport && v.mounted && v.readOnly && model.ntfsReady {
                Button {
                    model.mount(v, readOnly: false)
                } label: {
                    Label(L("ui.button.enable_write", "Enable Write"), systemImage: "pencil.circle")
                }
                .disabled(diskBusy)

                Divider()
            }

            ntfsVolumeOptions(v)
            if !v.unpartitionedPlaceholder {
                Button {
                    presentSheet(.maintenance(v))
                } label: {
                    Label(model.maintenancePresentation(v).button, systemImage: model.maintenancePresentation(v).symbol)
                }
                .disabled(diskBusy)
            }

            Button {
                model.toggleExcludeWholeFromEjectAll(v.whole)
            } label: {
                Label(
                    L("menu.exclude_eject_all", "Exclude from Eject All"),
                    systemImage: isPinned ? "checkmark" : "pin"
                )
            }

            Button {
                presentSheet(.format(FormatSheetID(id: v.whole)))
            } label: {
                Label(L("ui.menu.format_disk", "Format Disk %@…", v.whole), systemImage: "externaldrive.badge.plus")
            }
            .disabled(driveBlocked)

            Divider()

            Button {
                model.eject(v)
            } label: {
                Label(L("ui.button.eject", "Eject Drive"), systemImage: "eject.fill")
            }
            .disabled(driveBlocked)
        }
    }

    @ViewBuilder
    private func volumeAccessActions(_ v: Volume) -> some View {
        if v.mounted {
            Button { model.open(v) } label: {
                Label(L("ui.button.open", "Open"), systemImage: "folder")
            }
            .disabled(v.hasConnectionIssue)
        }
        if !v.mounted && v.canMount {
            Button(L("ui.button.mount", "Mount")) { model.mount(v, readOnly: false) }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
            Button(L("ui.button.read_only", "Read-Only")) { model.mount(v, readOnly: true) }
        }
        if v.ntfs && !v.hasLegacyExport && v.mounted && v.readOnly && model.ntfsReady {
            Button(L("ui.button.enable_write", "Enable Write")) { model.mount(v, readOnly: false) }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
        }
        if v.locked {
            Button(L("ui.button.unlock", "Unlock…")) { model.utility() }
        }
    }

    @ViewBuilder
    private func ntfsVolumeOptions(_ v: Volume) -> some View {
        if v.ntfs && v.canMount {
            let title = L("ui.ntfs.auto_mode", "NTFS automount")
            let temporary = NTFSPreferences.persistentKey(v) == nil
            Menu {
                Picker(title, selection: Binding(get: {
                    model.ntfsPreferences.mode(v)
                }, set: { model.setAutomount($0, for: v) })) {
                    Text(L("access.read_write", "Read & Write")).tag(NTFSPreferences.Mode.automatic)
                    Text(L("access.read_only", "Read-Only")).tag(NTFSPreferences.Mode.readOnly)
                    Text(L("ui.ntfs.manual", "Manual")).tag(NTFSPreferences.Mode.manual)
                }
                .pickerStyle(.inline)
            } label: {
                Label(temporary ? title + " · " + L("ui.ntfs.this_session", "This session only") : title,
                      systemImage: "externaldrive.badge.checkmark")
            }
            .disabled(model.isDiskBusy(v.whole) || NTFSPreferences.hasClone(v, in: model.volumes))
            if v.mounted && v.accessKnown {
                let local = isValidNTFSMountPath(v.mount, for: v)
                if local && !v.readOnly {
                    Button { model.releaseVolume(v, readOnly: true) } label: {
                        Label(L("access.read_only", "Read-Only"), systemImage: "eye")
                    }
                    .disabled(model.isDiskBusy(v.whole))
                }
                if local || v.readOnly {
                    Button { model.releaseVolume(v, readOnly: false) } label: {
                        Label(L("ui.ntfs.unmount", "Unmount volume"), systemImage: "externaldrive.badge.minus")
                    }
                    .disabled(model.isDiskBusy(v.whole))
                }
            }
            Divider()
        }
    }

    @ViewBuilder
    private func volumeSecondaryActions(_ v: Volume, grouped: Bool) -> some View {
        let isPinned = model.isWholeExcludedFromEjectAll(v.whole)
        if !v.unpartitionedPlaceholder {
            Button(model.maintenancePresentation(v).button) { presentSheet(.maintenance(v)) }
                .help(model.maintenancePresentation(v).help)
        }

        // Overflow menu holds destructive Format… safely away from Eject Drive!
        Menu {
            ntfsVolumeOptions(v)
            if v.mounted {
                Button(L("ui.menu.copy_path", "Copy Mount Path")) { model.copyPath(v) }
                Button(L("ui.menu.open_terminal", "Open in Terminal")) { model.openInTerminal(v) }
                    .disabled(v.hasConnectionIssue)
                Divider()
            }
            Button {
                model.toggleExcludeWholeFromEjectAll(v.whole)
            } label: {
                Label(
                    L("menu.exclude_eject_all", "Exclude from Eject All"),
                    systemImage: isPinned ? "checkmark" : "pin"
                )
            }
            Button {
                model.copyDeviceID(v)
            } label: {
                Text("\(L("ui.menu.copy_device", "Copy Device ID")) (\u{2066}/dev/\(v.id)\u{2069})")
                    .environment(\.layoutDirection, .leftToRight)
            }
            if !grouped {
                Divider()
                Button(L("ui.menu.format_disk", "Format Disk %@…", v.whole)) {
                    presentSheet(.format(FormatSheetID(id: v.whole)))
                }
                .disabled(model.legacyBlocksDrive(v.whole))
            }
            Button(L("ui.menu.open_disk_utility", "Open Disk Utility")) { model.utility() }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .fixedSize()
        .help(L("ui.help.more_actions", "More actions for this volume"))
        .accessibilityLabel(L("ui.a11y.more_actions", "More actions for %@", v.name))

        // Explicit Format… button ONLY on empty/unpartitioned or unrecognized drives!
        if !grouped && (v.unpartitionedPlaceholder || !v.supported) {
            Button(L("ui.button.format", "Format…")) { presentSheet(.format(FormatSheetID(id: v.whole))) }
                .disabled(model.legacyBlocksDrive(v.whole))
                .help(L("ui.help.format", "Erase and format physical disk %@ (NTFS, exFAT, APFS, HFS+, FAT32)", v.whole))
        }
    }

    @ViewBuilder
    private func volumeEjectAction(_ v: Volume) -> some View {
        HStack(spacing: 8) {
            if model.busyWholes.contains(v.whole) && !model.isEjecting(v) {
                ProgressView().controlSize(.mini)
            }
            Button {
                model.eject(v)
            } label: {
                Label(
                    model.isEjecting(v) ? L("ui.button.ejecting", "Ejecting…") : L("ui.button.eject", "Eject Drive"),
                    systemImage: "eject.fill"
                )
            }
            .disabled(model.legacyBlocksDrive(v.whole))
            .help(L("ui.help.eject", "Safely eject all partitions on %@", v.whole))
        }
    }

    var body: some View {
        let _ = model.languageVersion
        VStack(alignment: .leading, spacing: 0) {
            // Unified Sequoia Glass Header (Zero Double Titlebar)
            HStack(spacing: 12) {
                AppBrandIconView(size: 42)

                VStack(alignment: .leading, spacing: 2) {
                    Text("MountBridge")
                        .font(.system(size: 20, weight: .bold))
                    Text(L("ui.app.tagline", "External Drives & Safe NTFS for macOS"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if !model.diskGroups.isEmpty {
                        Button {
                            model.ejectAll()
                        } label: {
                            Label(L("ui.button.eject_all", "Eject All"), systemImage: "eject.fill")
                        }
                        .controlSize(.small)
                        .disabled(!model.hasEjectableDrives)
                        .help(L("ui.help.eject_all", "Safely eject all external drives (⌘⇧E)"))
                        .accessibilityLabel(L("ui.a11y.eject_all", "Eject all external drives"))
                    }

                    Button {
                        model.refresh(userInitiated: true)
                    } label: {
                        ZStack {
                            Image(systemName: "arrow.clockwise")
                                .opacity(model.refreshing ? 0 : 1)
                            if model.refreshing {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.85)
                            }
                        }
                    }
                    .controlSize(.small)
                    .help(L("ui.help.refresh", "Refresh connected drives (⌘R)"))
                    .accessibilityLabel(L("ui.a11y.refresh", "Refresh connected drives"))
                    .disabled(model.globalBusy || model.refreshing)

                    Button {
                        triggerSettings()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .controlSize(.small)
                    .help(L("ui.help.settings", "Open Settings (⌘,)"))
                    .accessibilityLabel(L("ui.a11y.settings", "Open MountBridge Settings"))
                }
            }
            .padding(.top, hasUnifiedTitlebarInset ? 32 : 16)
            .padding(.bottom, 13)
            .padding(.horizontal, 18)
            .background(.ultraThinMaterial)

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)

            // Main Content Area
            VStack(alignment: .leading, spacing: 10) {
                // Status Banner — shown only when active operation, warning, or noteworthy feedback exists
                if Self.shouldShowStatusBanner(
                    message: model.message,
                    warning: model.warning,
                    initialized: model.initialized,
                    busy: model.busy || model.hasActiveEjections,
                    refreshing: model.refreshing
                ) {
                    let bannerBusy = model.busy || model.hasActiveEjections
                    HStack(spacing: 8) {
                        if bannerBusy && !model.warning {
                            ProgressView()
                                .controlSize(.mini)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: model.warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(model.warning ? Color.orange : Color.teal)
                                .accessibilityHidden(true)
                        }
                        Text(model.message)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if !bannerBusy && model.initialized {
                            Button {
                                model.dismissFeedback()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(L("ui.button.dismiss", "Dismiss"))
                            .accessibilityLabel(L("ui.button.dismiss", "Dismiss"))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background((model.warning ? Color.orange : Color.teal).opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder((model.warning ? Color.orange : Color.teal).opacity(0.20), lineWidth: 1)
                    )
                    .padding(.horizontal, 18)
                }

                // Drives List
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(model.ejections.values.sorted { $0.whole < $1.whole }) { card in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        if card.running {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: card.warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                                .foregroundStyle(card.warning ? Color.orange : Color.teal)
                                                .accessibilityHidden(true)
                                        }
                                        Text("\(card.name) · \(card.whole)").font(.headline)
                                        Spacer()
                                        if card.running {
                                            Button(L("ui.button.cancel_wait", "Cancel Wait")) { model.cancelEjection(card.whole) }
                                                .controlSize(.small)
                                        } else {
                                            Button(L("ui.button.dismiss", "Dismiss")) { model.ejections.removeValue(forKey: card.whole) }
                                                .controlSize(.small)
                                        }
                                    }
                                    Text(card.message)
                                        .font(.system(size: 12))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if card.running && (!card.blockers.isEmpty || card.stoppingBlockers) {
                                        EjectBlockerSectionView(model: model, card: card, compact: false)
                                    }
                                }
                                .padding(13)
                                .background((card.warning ? Color.orange : Color.teal).opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder((card.warning ? Color.orange : Color.teal).opacity(0.20), lineWidth: 1)
                                )
                            }

                            if model.volumes.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "cable.connector")
                                        .font(.system(size: 36))
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    Text(L("ui.empty.title", "Connect a Drive"))
                                        .font(.headline)
                                    Text(L("ui.empty.subtitle", "External drives and USB storage devices will appear here automatically."))
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                    Text(L("menubar.drop_hint", "Drop a drive or folder here to safely eject"))
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 44)
                            }

                            ForEach(model.diskGroups) { group in
                                let isSelected = model.selectedWhole == group.whole
                                Group {
                                    if group.volumes.count == 1, let v = group.volumes.first {
                                        DriveCardContainer(isSelected: isSelected, onSelect: {
                                            model.selectedWhole = group.whole
                                        }) {
                                            volumeRow(v, grouped: false)
                                        }
                                    } else if let primary = group.volumes.first {
                                        let groupBusy = model.isDiskBusy(group.whole)
                                        let driveBlocked = groupBusy || model.legacyBlocksDrive(group.whole)
                                        let groupPinned = model.isWholeExcludedFromEjectAll(group.whole)
                                        DriveCardContainer(isSelected: isSelected, onSelect: {
                                            model.selectedWhole = group.whole
                                        }) {
                                            VStack(alignment: .leading, spacing: 11) {
                                                HStack(spacing: 10) {
                                                    ZStack {
                                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                            .fill(Color.teal.opacity(0.13))
                                                            .frame(width: 34, height: 34)
                                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                            .strokeBorder(Color.teal.opacity(0.20), lineWidth: 0.75)
                                                            .frame(width: 34, height: 34)
                                                        Image(systemName: "externaldrive.connected.to.line.below")
                                                            .font(.system(size: 16, weight: .semibold))
                                                            .foregroundStyle(.teal)
                                                    }
                                                    .accessibilityHidden(true)

                                                    VStack(alignment: .leading, spacing: 2) {
                                                        HStack(spacing: 6) {
                                                            Text(group.mediaName)
                                                                .font(.system(size: 15, weight: .semibold))
                                                                .lineLimit(1)
                                                            if groupPinned {
                                                                PinnedBadgeView()
                                                            }
                                                        }
                                                        Text([
                                                            group.schemeLabel,
                                                            L("ui.card.partitions_count", "%d partitions", group.volumes.count),
                                                            group.whole,
                                                        ].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                                                        .font(.system(size: 11))
                                                        .foregroundStyle(.secondary)
                                                    }

                                                    Spacer()

                                                    // Safe placement: Format Disk inside overflow menu on multi-partition cards!
                                                    Menu {
                                                        Button {
                                                            model.toggleExcludeWholeFromEjectAll(group.whole)
                                                        } label: {
                                                            Label(
                                                                L("menu.exclude_eject_all", "Exclude from Eject All"),
                                                                systemImage: groupPinned ? "checkmark" : "pin"
                                                            )
                                                        }
                                                        Divider()
                                                        Button(L("ui.menu.format_disk", "Format Disk %@…", group.whole)) {
                                                            presentSheet(.format(FormatSheetID(id: group.whole)))
                                                        }
                                                        .disabled(driveBlocked)
                                                        Button(L("ui.menu.open_disk_utility", "Open Disk Utility")) {
                                                            model.utility()
                                                        }
                                                    } label: {
                                                        Image(systemName: "ellipsis")
                                                    }
                                                    .menuStyle(.button)
                                                    .buttonStyle(.bordered)
                                                    .menuIndicator(.hidden)
                                                    .controlSize(.small)
                                                    .fixedSize()
                                                    .disabled(groupBusy)
                                                    .help(L("ui.help.more_actions", "More actions for this volume"))
                                                    .accessibilityLabel(L("ui.a11y.more_actions", "More actions for %@", group.mediaName))

                                                    Button {
                                                        model.eject(primary)
                                                    } label: {
                                                        Label(
                                                            model.isEjectingWhole(group.whole) ? L("ui.button.ejecting", "Ejecting…") : L("ui.button.eject", "Eject Drive"),
                                                            systemImage: "eject.fill"
                                                        )
                                                    }
                                                    .controlSize(.small)
                                                    .disabled(driveBlocked)
                                                    .help(L("ui.help.eject", "Safely eject all partitions on %@", group.whole))
                                                }

                                                ForEach(group.volumes) { v in
                                                    Divider()
                                                    volumeRow(v, grouped: true)
                                                }
                                            }
                                        }
                                    }
                                }
                                .id(group.whole)
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                    }
                    .frame(minHeight: 160)
                    .onReceive(model.revealDrive) { whole in
                        scrollProxy.scrollTo(whole)
                    }
                }

                // Compact NTFS Status Strip
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        HStack(spacing: 9) {
                            Image(systemName: model.ntfsPermissionRequired ? "lock.shield.fill" : (model.ntfsReady ? "checkmark.seal.fill" : "info.circle.fill"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(model.ntfsReady && !model.ntfsPermissionRequired ? Color.teal : Color.orange)
                                .accessibilityHidden(true)

                            Text(model.ntfsStatusSummary)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        Spacer(minLength: 8)

                        ntfsStatusStripButtons
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 9) {
                            Image(systemName: model.ntfsPermissionRequired ? "lock.shield.fill" : (model.ntfsReady ? "checkmark.seal.fill" : "info.circle.fill"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(model.ntfsReady && !model.ntfsPermissionRequired ? Color.teal : Color.orange)
                                .accessibilityHidden(true)

                            Text(model.ntfsStatusSummary)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 0)
                        }

                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            ntfsStatusStripButtons
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9.5)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                )
                .padding(.horizontal, 18)
            }
            .padding(.top, 10)
            .padding(.bottom, 12)

            // Sleek Translucent Footer Bar
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)

            HStack(spacing: 6) {
                FooterLinkButton(
                    title: L("ui.button.disk_utility", "Disk Utility"),
                    systemImage: "internaldrive"
                ) {
                    model.utility()
                }
                FooterLinkButton(
                    title: L("ui.button.logs", "Logs & Diagnostics"),
                    systemImage: "doc.text.magnifyingglass"
                ) {
                    presentSheet(.log)
                }
                FooterLinkButton(
                    title: L("ui.menu.help", "Help"),
                    systemImage: "questionmark.circle"
                ) {
                    triggerHelp()
                }

                Spacer(minLength: 8)

                FooterLinkButton(
                    title: "MountBridge \(AppIdentity.displayVersion)",
                    muted: true
                ) {
                    triggerAbout()
                }
                .help(L("ui.menu.about", "About MountBridge"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
        }
        .frame(minWidth: 600, minHeight: 460)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay {
            if isDropTargeted {
                DropOverlayView()
            }
        }
        .animation(.easeOut(duration: 0.16), value: isDropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            loadDroppedFileURLs(from: providers) { urls in
                _ = model.ejectDroppedURLs(urls)
            }
        }
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MountBridgeShowLog"))) { _ in
            presentSheet(.log)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MountBridgeShowOnboarding"))) { _ in
            presentSheet(.onboarding)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MountBridgeShowSettings"))) { _ in
            triggerSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MountBridgeShowHelp"))) { _ in
            triggerHelp()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MountBridgeShowMaintenance"))) { note in
            if let id = note.object as? String,
               let volume = model.volumes.first(where: { $0.identity == id }) {
                presentSheet(.maintenance(volume))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MountBridgeShowFormat"))) { note in
            if let whole = note.object as? String, !whole.isEmpty {
                presentSheet(.format(FormatSheetID(id: whole)))
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            guard let next = pendingSheet else { return }
            pendingSheet = nil
            if let current = activeSheet, current.isProtectedWorkflow {
                return
            }
            if activeSheet == nil {
                presentSheet(next)
            }
        }) { sheet in
            switch sheet {
            case .maintenance(let volume):
                MaintenanceView(model: model, volume: volume)
            case .format(let item):
                FormatView(model: model, whole: item.id)
            case .onboarding:
                OnboardingView(model: model)
            case .settings:
                SettingsView(model: model, onOpenOnboarding: {
                    presentSheet(.onboarding)
                })
            case .help:
                HelpView(
                    model: model,
                    onOpenOnboarding: { presentSheet(.onboarding) },
                    onOpenSettings: { triggerSettings() }
                )
            case .about:
                AboutView(model: model)
            case .ntfs:
                ntfsDetailsSheet
            case .log:
                diagnosticsLogSheet
            }
        }
    }

    @ViewBuilder
    private var ntfsStatusStripButtons: some View {
        HStack(spacing: 8) {
            if model.ntfsOutdated || (model.ntfsConfigured && model.ntfsUpdateAvailable) {
                Button(L("ui.button.update_ntfs", "Update NTFS Service…")) {
                    model.setupNTFS(quietUI: true)
                }
                .controlSize(.small)
                .disabled(model.globalBusy || model.hasUninterruptibleOperation)
            }

            if !model.ntfsReady || model.ntfsPermissionRequired {
                Button(L("ui.button.setup_ntfs_short", "Set Up NTFS…")) {
                    presentSheet(.onboarding)
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .controlSize(.small)
            } else {
                Button(L("ui.button.ntfs_details", "NTFS Details")) {
                    presentSheet(.ntfs)
                }
                .controlSize(.small)
            }
        }
    }

    private var ntfsDetailsSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(L("ui.ntfs_sheet.title", "NTFS Support"), systemImage: "externaldrive.badge.checkmark")
                .font(.title2.bold())
                .foregroundStyle(.primary)

            Text(L("ui.ntfs_sheet.subtitle", "Safe reading, writing, and formatting for Windows NTFS drives"))
                .font(.headline)

            Text(L("ui.ntfs_sheet.overview", "Write access is enabled automatically once a drive passes safety checks and displays \"Read & Write\". Before enabling writes, MountBridge verifies volume health without modifying your files."))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            Text(model.ntfsStatus)
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)

            Text(L("ui.ntfs_sheet.safety", "MountBridge checks volume cleanliness, pending Windows journals, and hibernation state. Interrupted Windows sessions are recovered with rollback support, while hibernated or chkdsk-flagged drives stay read-only."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.ntfsPermissionRequired {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(L("ui.ntfs_sheet.fda_hint", "Open System Settings → Privacy & Security → Full Disk Access, click “+”, select MountBridge NTFS.app (use Shift+Cmd+G or Copy Path), and enable it. Refresh the drive list and select Enable Write."))
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Button(L("ui.button.copy_path", "Copy Path")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(resolvedServiceAppURL().path, forType: .string)
                            model.report(L("ui.msg.path_copied", "Mount path copied to clipboard."))
                        }.fixedSize()
                        Button(L("ui.button.reveal_service", "Reveal Service")) {
                            NSWorkspace.shared.activateFileViewerSelecting([resolvedServiceAppURL()])
                        }.fixedSize()
                        Button(L("ui.button.open_privacy", "Open Privacy Settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                NSWorkspace.shared.open(url)
                            }
                        }.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Button(L("ui.button.copy_path", "Copy Path")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(resolvedServiceAppURL().path, forType: .string)
                                model.report(L("ui.msg.path_copied", "Mount path copied to clipboard."))
                            }.fixedSize()
                            Button(L("ui.button.reveal_service", "Reveal Service")) {
                                NSWorkspace.shared.activateFileViewerSelecting([resolvedServiceAppURL()])
                            }.fixedSize()
                        }
                        Button(L("ui.button.open_privacy", "Open Privacy Settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                NSWorkspace.shared.open(url)
                            }
                        }.fixedSize()
                    }
                }
                .controlSize(.small)
            }

            DisclosureGroup(L("ui.disclosure.technical_details", "Technical Details")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L(
                        "ui.ntfs_sheet.tech_body",
                        "Engine: %@ · Write cache: %@ · NTFS formatting verifies each new volume before mounting.",
                        model.ntfsBackendDisplayName,
                        model.effectiveNTFSCacheMode.displayName
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    if model.guardLogExists {
                        Button(L("ui.button.open_guard_log", "Open Guard Log")) {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/Library/Logs/MountBridge/guard.log"))
                        }
                        .controlSize(.mini)
                    }
                }
                .padding(.top, 6)
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            HStack {
                Button(L("ui.button.setup_wizard", "NTFS Setup Wizard…")) {
                    presentSheet(.onboarding)
                }
                if !model.ntfsConfigured || model.ntfsUpdateAvailable {
                    Button(model.ntfsConfigured
                           ? L("ui.button.update_ntfs", "Update NTFS Service…")
                           : L("ui.button.setup_ntfs", "Set Up NTFS Service…")) {
                        activeSheet = nil
                        model.setupNTFS(quietUI: true)
                    }
                    .disabled(model.globalBusy || model.hasUninterruptibleOperation)
                }
                Spacer()
                Button(L("ui.button.got_it", "Got It")) { activeSheet = nil }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(minWidth: 500, idealWidth: 540, maxWidth: 600)
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
    }

    @ViewBuilder
    private var diagnosticsHeaderButtons: some View {
        HStack(spacing: 8) {
            Button(L("ui.button.copy_diagnostics", "Copy Diagnostics")) { model.copyDiagnostics() }
                .controlSize(.small)
            Button(L("ui.button.save_report", "Save Report…")) { model.exportDiagnostics() }
                .controlSize(.small)
        }
    }

    private var diagnosticsLogSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(L("ui.button.logs", "Logs & Diagnostics"))
                        .font(.title2.bold())
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    diagnosticsHeaderButtons
                        .fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("ui.button.logs", "Logs & Diagnostics"))
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        diagnosticsHeaderButtons
                        Spacer(minLength: 0)
                    }
                }
            }
            ScrollView {
                Text(model.events.isEmpty ? L("ui.msg.log_empty", "No events recorded yet.") : model.events.joined(separator: "\n\n"))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.guardLogExists {
                DisclosureGroup(L("ui.disclosure.technical_details", "Technical Details")) {
                    HStack {
                        Button(L("ui.button.open_guard_log", "Open Guard Log")) {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/Library/Logs/MountBridge/guard.log"))
                        }
                        .controlSize(.small)
                        Spacer()
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            HStack {
                Button(L("ui.button.copy_log", "Copy Log")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.events.joined(separator: "\n"), forType: .string)
                    model.report(L("ui.msg.log_copied", "Event log copied to clipboard."))
                }
                Spacer()
                Button(L("ui.button.close", "Close")) { activeSheet = nil }
                    .keyboardShortcut(.cancelAction)
            }
            .controlSize(.small)
        }
        .padding(22)
        .frame(minWidth: 540, idealWidth: 640, minHeight: 380, idealHeight: 460)
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
    }
}

// MARK: - Status Item Drag & Drop Overlay

final class StatusItemDropView: NSView {
    var onLeftClick: (() -> Void)?
    var onRightClick: (() -> Void)?
    var onOptionClick: (() -> Void)?
    var canAcceptURLs: (([URL]) -> Bool)?
    var onDropURLs: (([URL]) -> Bool)?

    private var isDragHighlighted = false {
        didSet {
            if oldValue != isDragHighlighted {
                needsDisplay = true
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isDragHighlighted else { return }
        let pillRect = bounds.insetBy(dx: 1, dy: 2)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)
        NSColor.systemTeal.withAlphaComponent(0.32).setFill()
        path.fill()
        NSColor.systemTeal.withAlphaComponent(0.85).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) {
            onRightClick?()
        } else if flags.contains(.option) {
            onOptionClick?()
        } else {
            onLeftClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    private func fileURLs(from sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = fileURLs(from: sender)
        let accepted = canAcceptURLs?(urls) == true
        isDragHighlighted = accepted
        return accepted ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = fileURLs(from: sender)
        let accepted = canAcceptURLs?(urls) == true
        isDragHighlighted = accepted
        return accepted ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDragHighlighted = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        isDragHighlighted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDragHighlighted = false
        let urls = fileURLs(from: sender)
        return onDropURLs?(urls) ?? false
    }
}

// MARK: - AppDelegate & Menu Bar

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, NSMenuItemValidation, NSPopoverDelegate {
    private static let reopenNotificationName = Notification.Name("io.github.mountbridge.reopen")

    let model = Model()
    var status: NSStatusItem!
    var statusMenu: NSMenu!
    var statusPopover: NSPopover?
    var statusDropView: StatusItemDropView?
    var drivesMenu: NSMenu?
    var window: NSWindow!
    var settingsWindow: NSWindow?
    var helpWindow: NSWindow?
    var aboutWindow: NSWindow?
    var observations = Set<AnyCancellable>()
    var terminationPending = false
    private var reopenObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var lastPopoverCloseUptime: TimeInterval = 0
    private var pendingInitWaiters: [UUID: AnyCancellable] = [:]

    deinit {
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    private var managedWindows: [NSWindow] {
        [window, settingsWindow, helpWindow, aboutWindow].compactMap { $0 }
    }

    private func activateRegularWindow(_ target: NSWindow?) {
        guard let target else { return }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.unhide(nil)
        if target.isMiniaturized {
            target.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        target.makeKeyAndOrderFront(nil)
    }

    private func syncActivationPolicyAfterWindowClose() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let anyPresent = self.managedWindows.contains { $0.isVisible || $0.isMiniaturized }
            if !anyPresent && NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    private static func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }
        let propData = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))
        return propData?.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
    }

    private func ensureStatusPopover() -> NSPopover {
        if let existing = statusPopover {
            return existing
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let rootView = MenuBarPopoverView(
            model: model,
            onOpenMainWindow: { [weak self] in self?.show() },
            onOpenSettings: { [weak self] in self?.openSettingsWindow() },
            onOpenMaintenance: { [weak self] volume in
                guard let self else { return }
                self.model.reveal(volume.whole)
                self.show()
                NotificationCenter.default.post(name: Notification.Name("MountBridgeShowMaintenance"), object: volume.identity)
            },
            onOpenFormat: { [weak self] whole in
                guard let self else { return }
                self.model.reveal(whole)
                self.show()
                NotificationCenter.default.post(name: Notification.Name("MountBridgeShowFormat"), object: whole)
            },
            onDismissPopover: { [weak self] in self?.statusPopover?.performClose(nil) },
            onQuit: { [weak self] in self?.quit() }
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hostingController
        statusPopover = popover
        return popover
    }

    func popoverDidClose(_ notification: Notification) {
        lastPopoverCloseUptime = ProcessInfo.processInfo.systemUptime
    }

    func toggleStatusPopover() {
        let popover = ensureStatusPopover()
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        if lastPopoverCloseUptime > 0 && (ProcessInfo.processInfo.systemUptime - lastPopoverCloseUptime) < 0.22 {
            return
        }
        guard let button = status?.button else { return }
        model.schedule()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func showClassicStatusMenu() {
        statusPopover?.performClose(nil)
        guard let status, let statusMenu else { return }
        status.menu = statusMenu
        status.button?.performClick(nil)
        status.menu = nil
    }

    @objc func handleStatusButtonAction(_ sender: Any?) {
        guard status?.menu == nil else { return }
        if let event = NSApp.currentEvent {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.type == .rightMouseUp || event.type == .rightMouseDown || flags.contains(.control) {
                showClassicStatusMenu()
                return
            }
            if flags.contains(.option) {
                statusPopover?.performClose(nil)
                show()
                return
            }
        }
        toggleStatusPopover()
    }

    func handleMainWindowKeyEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let significantFlags = flags.intersection([.command, .option, .control, .shift])

        // ⌘1–⌘9 direct drive selection
        if significantFlags == .command,
           let chars = event.charactersIgnoringModifiers,
           chars.count == 1,
           let first = chars.first,
           let digit = first.wholeNumberValue,
           (1...9).contains(digit) {
            model.selectDrive(atIndex: digit - 1)
            return true
        }

        // Plain Up / Down arrow selection
        if significantFlags.isEmpty {
            switch event.keyCode {
            case 126: // Up Arrow
                model.moveSelection(delta: -1)
                return true
            case 125: // Down Arrow
                model.moveSelection(delta: 1)
                return true
            case 36, 76: // Return / Keypad Enter
                guard let selected = model.selectedVolume else { return false }
                guard !model.isDiskBusy(selected.whole) else { return true }
                if selected.mounted {
                    model.open(selected)
                    return true
                } else if selected.canMount {
                    model.mount(selected, readOnly: false)
                    return true
                }
                return false
            default:
                break
            }
        }
        return false
    }

    private func installMainWindowKeyMonitor() {
        #if !UI_TEST
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let mainWindow = self.window,
                  mainWindow.isKeyWindow,
                  mainWindow.attachedSheet == nil else {
                return event
            }
            if let responder = mainWindow.firstResponder,
               responder is NSTextView || responder is NSTextField {
                return event
            }
            return self.handleMainWindowKeyEvent(event) ? nil : event
        }
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentity.bundleIdentifier)
            .filter { $0.processIdentifier != getpid() }
        if let other = others.first {
            DistributedNotificationCenter.default().postNotificationName(
                Self.reopenNotificationName,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            other.activate(options: [.activateAllWindows])
            NSApp.terminate(nil)
            return
        }

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.show()
        }

        NotificationManager.requestAuthorizationIfNeeded()

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu = NSMenu()
        statusMenu.delegate = self
        status.menu = nil
        if let button = status.button {
            button.target = self
            button.action = #selector(handleStatusButtonAction(_:))
            let dropView = StatusItemDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onLeftClick = { [weak self] in self?.toggleStatusPopover() }
            dropView.onRightClick = { [weak self] in self?.showClassicStatusMenu() }
            dropView.onOptionClick = { [weak self] in
                self?.statusPopover?.performClose(nil)
                self?.show()
            }
            dropView.canAcceptURLs = { [weak self] urls in
                guard let self else { return false }
                return urls.contains { Model.volumeForDroppedURL($0, volumes: self.model.volumes) != nil }
            }
            dropView.onDropURLs = { [weak self] urls in
                guard let self else { return false }
                return self.model.ejectDroppedURLs(urls) > 0
            }
            button.addSubview(dropView)
            statusDropView = dropView
        }
        updateStatusBarAppearance(cards: model.ejections)

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "MountBridge"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.contentView = NSHostingView(
            rootView: MainView(
                model: model,
                onOpenSettings: { [weak self] in self?.openSettingsWindow() },
                onOpenHelp: { [weak self] in self?.openHelpWindow() },
                onOpenAbout: { [weak self] in self?.openAboutWindow() },
                hasUnifiedTitlebarInset: true
            )
        )
        window.center()
        window.setFrameAutosaveName("MountBridgeMainWindow")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 600, height: 460)

        setupMainMenu()
        NSApp.servicesProvider = self
        installMainWindowKeyMonitor()

        model.$ejections.receive(on: DispatchQueue.main).sink { [weak self] cards in
            guard let self else { return }
            self.updateStatusBarAppearance(cards: cards)
            self.finishTerminationIfReady()
        }.store(in: &observations)

        model.$warning.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.updateStatusBarAppearance(cards: self.model.ejections)
        }.store(in: &observations)

        model.$ntfsPermissionRequired.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.updateStatusBarAppearance(cards: self.model.ejections)
        }.store(in: &observations)

        model.$showMenuBarDriveCount.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.updateStatusBarAppearance(cards: self.model.ejections)
        }.store(in: &observations)

        model.$volumes.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.updateStatusBarAppearance(cards: self.model.ejections)
            self.updateDrivesMenuItems()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.snapshot() }
        }.store(in: &observations)

        model.$selectedWhole.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.updateDrivesMenuItems()
        }.store(in: &observations)

        model.$excludedFromEjectAllIDs.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.updateDrivesMenuItems()
        }.store(in: &observations)

        model.$ntfsReady.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.updateDrivesMenuItems()
        }.store(in: &observations)

        model.$languageVersion.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.setupMainMenu()
            self.settingsWindow?.title = L("ui.settings.title", "Settings")
            self.helpWindow?.title = L("help.title", "MountBridge Help")
            self.aboutWindow?.title = L("ui.menu.about", "About MountBridge")
            self.updateStatusBarAppearance(cards: self.model.ejections)
        }.store(in: &observations)

        model.$busyWholes.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.finishTerminationIfReady()
        }.store(in: &observations)

        model.$globalBusy.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.finishTerminationIfReady()
        }.store(in: &observations)

        model.$formattingRunning.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.finishTerminationIfReady()
        }.store(in: &observations)

        model.$maintenanceActiveWholes.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.finishTerminationIfReady()
        }.store(in: &observations)

        if CommandLine.arguments.contains("--no-automount") { model.auto = false }
        model.start()
        if CommandLine.arguments.contains("--enable-login") && SMAppService.mainApp.status != .enabled {
            model.toggleLogin()
        }

        // Open main window on normal launch, but stay quietly in the menu bar
        // when started via --background or as a macOS Login Item.
        let launchHidden = CommandLine.arguments.contains("--background") || Self.launchedAsLoginItem()
        let forceShow = CommandLine.arguments.contains("--show")
        if forceShow || !launchHidden {
            show()
            let key = "ntfsSetupOffered"
            if !UserDefaults.standard.bool(forKey: key) {
                withInitializedInventory { [weak self] in
                    guard let self, !self.model.quitting, self.model.windowVisible,
                          !self.model.ntfsConfigured, !self.model.busy else { return }
                    if OnboardingEnvironmentSnapshot.detectRunningFromApplications() {
                        UserDefaults.standard.set(true, forKey: key)
                    }
                    self.openOnboardingMenu()
                }
            }
        }
    }

    // MARK: - Dock Drag & Drop & Finder Services

    private func withInitializedInventory(_ action: @escaping () -> Void) {
        if model.initialized {
            action()
            return
        }
        let waiterID = UUID()
        var completed = false
        var fallbackWork: DispatchWorkItem?
        let finish = { [weak self] in
            guard !completed else { return }
            completed = true
            self?.pendingInitWaiters.removeValue(forKey: waiterID)?.cancel()
            fallbackWork?.cancel()
            fallbackWork = nil
            action()
        }
        let cancellable = model.$initialized
            .filter { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { _ in
                finish()
            }
        pendingInitWaiters[waiterID] = cancellable
        let timeout = DispatchWorkItem {
            finish()
        }
        fallbackWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: timeout)
        model.refresh(userInitiated: false)
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else {
            show()
            return
        }
        withInitializedInventory { [weak self] in
            guard let self else { return }
            if self.model.ejectDroppedURLs(urls) == 0 {
                self.show()
            }
        }
    }

    static func fileURLs(from pboard: NSPasteboard) -> [URL] {
        if let urls = pboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return urls
        }
        if let paths = pboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            return paths.map { URL(fileURLWithPath: $0) }
        }
        return []
    }

    @objc(ejectFromService:userData:error:)
    func ejectFromService(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = Self.fileURLs(from: pboard)
        guard !urls.isEmpty else { return }
        withInitializedInventory { [weak self] in
            guard let self else { return }
            if self.model.ejectDroppedURLs(urls) == 0 {
                self.show()
            }
        }
    }

    @objc(inspectFromService:userData:error:)
    func inspectFromService(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = Self.fileURLs(from: pboard)
        guard !urls.isEmpty else {
            show()
            return
        }
        withInitializedInventory { [weak self] in
            guard let self else { return }
            guard let matched = urls.compactMap({ Model.volumeForDroppedURL($0, volumes: self.model.volumes) }).first else {
                self.show()
                return
            }
            self.model.reveal(matched.whole)
            self.show()
            NotificationCenter.default.post(name: Notification.Name("MountBridgeShowMaintenance"), object: matched.identity)
        }
    }

    // MARK: - Top-Level Menu Validation & Dynamic Drive Titles

    private func configureMountOrWriteMenuItem(_ item: NSMenuItem, for selected: Volume?) -> Bool {
        guard let selected else {
            item.isHidden = true
            item.title = L("ui.button.mount", "Mount")
            return false
        }
        if !selected.mounted && selected.canMount {
            item.isHidden = false
            item.title = L("ui.button.mount", "Mount")
            return !model.isDiskBusy(selected.whole)
        }
        if selected.ntfs && !selected.hasLegacyExport && selected.mounted && selected.readOnly {
            item.isHidden = false
            item.title = L("ui.button.enable_write", "Enable Write")
            return model.ntfsReady && !model.isDiskBusy(selected.whole)
        }
        item.isHidden = true
        item.title = L("ui.button.mount", "Mount")
        return false
    }

    func updateDrivesMenuItems() {
        guard let drivesMenu else { return }
        let selected = model.selectedVolume
        for item in drivesMenu.items {
            switch item.action {
            case #selector(openSelectedDriveMenu):
                if let selected {
                    item.title = L("menu.open_named", "Open “%@”", selected.name)
                } else {
                    item.title = L("menu.open_selected", "Open Selected Drive")
                }
            case #selector(mountOrEnableWriteSelectedMenu):
                _ = configureMountOrWriteMenuItem(item, for: selected)
            case #selector(inspectSelectedDriveMenu):
                item.title = model.maintenancePresentation(selected).button
            case #selector(formatSelectedMenu):
                if let selected {
                    item.title = L("ui.menu.format_disk", "Format Disk %@…", selected.whole)
                } else {
                    item.title = L("ui.button.format", "Format…")
                }
            case #selector(ejectSelectedDriveMenu):
                if let selected {
                    item.title = L("menu.eject_named", "Eject “%@”", selected.name)
                } else {
                    item.title = L("menu.eject_selected", "Eject Selected Drive")
                }
            case #selector(toggleSelectedExcludeMenu):
                if let selected {
                    item.state = model.isWholeExcludedFromEjectAll(selected.whole) ? .on : .off
                } else {
                    item.state = .off
                }
            default:
                break
            }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let selected = model.selectedVolume
        switch menuItem.action {
        case #selector(openSelectedDriveMenu):
            if let selected {
                menuItem.title = L("menu.open_named", "Open “%@”", selected.name)
                return selected.mounted && !model.isEjecting(selected) && !selected.hasConnectionIssue
            }
            menuItem.title = L("menu.open_selected", "Open Selected Drive")
            return false
        case #selector(openSelectedTerminalMenu):
            guard let selected else { return false }
            return selected.mounted && !model.isEjecting(selected) && !selected.hasConnectionIssue
        case #selector(copySelectedPathMenu):
            guard let selected else { return false }
            return selected.mounted && !model.isEjecting(selected)
        case #selector(mountOrEnableWriteSelectedMenu):
            return configureMountOrWriteMenuItem(menuItem, for: selected)
        case #selector(inspectSelectedDriveMenu):
            menuItem.title = model.maintenancePresentation(selected).button
            guard let selected else { return false }
            return !selected.unpartitionedPlaceholder && !model.isDiskBusy(selected.whole)
        case #selector(formatSelectedMenu):
            if let selected {
                menuItem.title = L("ui.menu.format_disk", "Format Disk %@…", selected.whole)
                return !model.isDiskBusy(selected.whole) && !model.legacyBlocksDrive(selected.whole)
            }
            menuItem.title = L("ui.button.format", "Format…")
            return false
        case #selector(toggleSelectedExcludeMenu):
            guard let selected else {
                menuItem.state = .off
                return false
            }
            menuItem.state = model.isWholeExcludedFromEjectAll(selected.whole) ? .on : .off
            return true
        case #selector(ejectSelectedDriveMenu):
            if let selected {
                menuItem.title = L("menu.eject_named", "Eject “%@”", selected.name)
                return !model.isDiskBusy(selected.whole) && !model.legacyBlocksDrive(selected.whole)
            }
            menuItem.title = L("menu.eject_selected", "Eject Selected Drive")
            return false
        case #selector(toggleMenuBarCountMenu):
            menuItem.state = model.showMenuBarDriveCount ? .on : .off
            return true
        case #selector(refreshMenu):
            return !model.globalBusy && !model.refreshing
        case #selector(ejectAllMenu):
            return model.hasEjectableDrives
        case #selector(quit):
            return !model.hasUninterruptibleOperation
        default:
            return true
        }
    }

    func setupMainMenu() {
        let main = NSMenu()

        // 1. App Menu (Apple HIG compliant)
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let aboutItem = appMenu.addItem(withTitle: L("ui.menu.about", "About MountBridge"), action: #selector(openAboutWindow), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: L("ui.menu.settings", "Settings…"), action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        let wizardItem = appMenu.addItem(withTitle: L("ui.menu.setup_wizard", "NTFS Setup Wizard…"), action: #selector(openOnboardingMenu), keyEquivalent: "")
        wizardItem.target = self
        appMenu.addItem(.separator())
        let servicesTitle = L("ui.menu.services", "Services")
        let servicesItem = appMenu.addItem(withTitle: servicesTitle, action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: servicesTitle)
        servicesItem.submenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("ui.menu.hide", "Hide MountBridge"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthersItem = appMenu.addItem(withTitle: L("ui.menu.hide_others", "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: L("ui.menu.show_all", "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let quitItem = appMenu.addItem(withTitle: L("ui.menu.quit", "Quit MountBridge"), action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        appItem.submenu = appMenu
        main.addItem(appItem)

        // 2. File Menu (Open MountBridge ⌘0, Close ⌘W, Export Diagnostics Report… ⇧⌘S, Open Disk Utility)
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: L("ui.menu.file", "File"))
        let openMainItem = fileMenu.addItem(withTitle: L("ui.menu.open_app", "Open MountBridge"), action: #selector(show), keyEquivalent: "0")
        openMainItem.target = self
        fileMenu.addItem(withTitle: L("ui.menu.close_window", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenu.addItem(.separator())
        let exportDiagItem = fileMenu.addItem(withTitle: L("ui.menu.export_diagnostics", "Export Diagnostics Report…"), action: #selector(exportDiagnosticsMenu), keyEquivalent: "s")
        exportDiagItem.keyEquivalentModifierMask = [.command, .shift]
        exportDiagItem.target = self
        let fileDiskUtilItem = fileMenu.addItem(withTitle: L("ui.menu.open_disk_utility", "Open Disk Utility"), action: #selector(openDiskUtilityMenu), keyEquivalent: "")
        fileDiskUtilItem.target = self
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        // 3. Drives Menu (Dedicated drive-aware commands & shortcuts)
        let drivesItem = NSMenuItem()
        let drivesMenu = NSMenu(title: L("menu.drives", "Drives"))
        drivesMenu.delegate = self

        let openSelItem = drivesMenu.addItem(withTitle: L("menu.open_selected", "Open Selected Drive"), action: #selector(openSelectedDriveMenu), keyEquivalent: "o")
        openSelItem.target = self

        let termSelItem = drivesMenu.addItem(withTitle: L("menu.open_terminal_selected", "Open in Terminal"), action: #selector(openSelectedTerminalMenu), keyEquivalent: "t")
        termSelItem.target = self

        let copyPathSelItem = drivesMenu.addItem(withTitle: L("menu.copy_path_selected", "Copy Mount Path"), action: #selector(copySelectedPathMenu), keyEquivalent: "c")
        copyPathSelItem.keyEquivalentModifierMask = [.command, .option]
        copyPathSelItem.target = self

        drivesMenu.addItem(.separator())

        let mountOrWriteItem = drivesMenu.addItem(withTitle: L("ui.button.mount", "Mount"), action: #selector(mountOrEnableWriteSelectedMenu), keyEquivalent: "")
        mountOrWriteItem.target = self

        let inspectSelItem = drivesMenu.addItem(withTitle: model.maintenancePresentation(model.selectedVolume).button, action: #selector(inspectSelectedDriveMenu), keyEquivalent: "i")
        inspectSelItem.target = self

        let formatSelItem = drivesMenu.addItem(withTitle: L("ui.button.format", "Format…"), action: #selector(formatSelectedMenu), keyEquivalent: "")
        formatSelItem.target = self

        drivesMenu.addItem(.separator())

        let excludeSelItem = drivesMenu.addItem(withTitle: L("menu.exclude_eject_all", "Exclude from Eject All"), action: #selector(toggleSelectedExcludeMenu), keyEquivalent: "")
        excludeSelItem.target = self

        let ejectSelItem = drivesMenu.addItem(withTitle: L("menu.eject_selected", "Eject Selected Drive"), action: #selector(ejectSelectedDriveMenu), keyEquivalent: "e")
        ejectSelItem.target = self

        let ejectAllItem = drivesMenu.addItem(withTitle: L("ui.menu.eject_all", "Eject All Drives"), action: #selector(ejectAllMenu), keyEquivalent: "e")
        ejectAllItem.keyEquivalentModifierMask = [.command, .shift]
        ejectAllItem.target = self

        drivesMenu.addItem(.separator())

        let refreshItem = drivesMenu.addItem(withTitle: L("ui.menu.refresh_list", "Refresh Drives"), action: #selector(refreshMenu), keyEquivalent: "r")
        refreshItem.target = self

        drivesItem.submenu = drivesMenu
        main.addItem(drivesItem)
        self.drivesMenu = drivesMenu
        updateDrivesMenuItems()

        // 4. Edit Menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L("ui.menu.edit", "Edit"))
        editMenu.addItem(withTitle: L("ui.menu.undo", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: L("ui.menu.redo", "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L("ui.menu.cut", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L("ui.menu.copy", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L("ui.menu.paste", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L("ui.menu.select_all", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        // 5. View Menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: L("ui.menu.view", "View"))
        let countToggleItem = viewMenu.addItem(withTitle: L("ui.menu.show_drive_count", "Show Drive Count in Menu Bar"), action: #selector(toggleMenuBarCountMenu), keyEquivalent: "")
        countToggleItem.target = self
        viewMenu.addItem(.separator())
        let logItem = viewMenu.addItem(withTitle: L("ui.button.logs", "Logs & Diagnostics"), action: #selector(openLogMenu), keyEquivalent: "l")
        logItem.target = self
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        // 6. Window Menu (Apple HIG standard)
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: L("ui.menu.window", "Window"))
        let openItem = winMenu.addItem(withTitle: L("ui.menu.open_app", "Open MountBridge"), action: #selector(show), keyEquivalent: "")
        openItem.target = self
        winMenu.addItem(.separator())
        winMenu.addItem(withTitle: L("ui.menu.minimize", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: L("ui.menu.zoom", "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winMenu.addItem(.separator())
        winMenu.addItem(withTitle: L("ui.menu.bring_all_front", "Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        winMenu.addItem(.separator())
        winItem.submenu = winMenu
        main.addItem(winItem)

        // 7. Help Menu (Apple HIG native NSApp.helpMenu)
        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: L("ui.menu.help", "Help"))
        let guideItem = helpMenu.addItem(withTitle: L("help.title", "MountBridge Help"), action: #selector(openHelpWindow), keyEquivalent: "?")
        guideItem.target = self
        let helpWizardItem = helpMenu.addItem(withTitle: L("ui.menu.setup_wizard", "NTFS Setup Wizard…"), action: #selector(openOnboardingMenu), keyEquivalent: "")
        helpWizardItem.target = self
        helpMenu.addItem(.separator())
        let copyDiagItem = helpMenu.addItem(withTitle: L("ui.button.copy_diagnostics", "Copy Diagnostics"), action: #selector(copyDiagnosticsMenu), keyEquivalent: "")
        copyDiagItem.target = self
        helpMenu.addItem(.separator())
        let licensesItem = helpMenu.addItem(withTitle: L("about.button.open_licenses", "Open Licenses Folder"), action: #selector(openLicensesFolderMenu), keyEquivalent: "")
        licensesItem.target = self
        helpItem.submenu = helpMenu
        main.addItem(helpItem)

        NSApp.mainMenu = main
        NSApp.servicesMenu = servicesMenu
        NSApp.windowsMenu = winMenu
        NSApp.helpMenu = helpMenu
    }

    static func statusBarSymbol(
        cards: [String: EjectCard],
        warning: Bool,
        ntfsPermissionRequired: Bool,
        hasConnectedDrives: Bool = true
    ) -> (symbolName: String, accessibilityDescription: String) {
        if cards.values.contains(where: { $0.running }) {
            return (
                "eject.circle.fill",
                L("ui.a11y.status_bar_ejecting", "MountBridge — Ejecting drive")
            )
        }
        if cards.values.contains(where: \.warning) || ntfsPermissionRequired || warning {
            return (
                "externaldrive.badge.exclamationmark",
                L("ui.a11y.status_bar_warning", "MountBridge — Attention needed")
            )
        }
        if cards.values.contains(where: { !$0.running && !$0.warning }) {
            return (
                "externaldrive.badge.checkmark",
                L("ui.a11y.status_bar_safe", "MountBridge — Safe to unplug drive")
            )
        }
        if !hasConnectedDrives {
            return (
                "externaldrive",
                L("ui.status.no_drives_hint", "No external drives connected.")
            )
        }
        return (
            "externaldrive.fill",
            L("ui.a11y.status_bar_ready", "MountBridge — External drives ready")
        )
    }

    static func statusBarTooltip(mountedCount: Int) -> String {
        mountedCount > 0
            ? L("menubar.tooltip_count", "MountBridge · %d external drive(s) mounted", mountedCount)
            : "MountBridge"
    }

    /// Notch-safe menu bar icon: optional concise mounted drive count next to template icon + dynamic tooltip.
    private func updateStatusBarAppearance(cards: [String: EjectCard]) {
        let mountedCount = model.volumes.filter(\.mounted).count
        let state = Self.statusBarSymbol(
            cards: cards,
            warning: model.warning || model.volumes.contains(where: { $0.hasConnectionIssue }),
            ntfsPermissionRequired: model.ntfsPermissionRequired,
            hasConnectedDrives: !model.volumes.isEmpty
        )
        let image = NSImage(systemSymbolName: state.symbolName, accessibilityDescription: state.accessibilityDescription)
        image?.isTemplate = true
        if let button = status?.button {
            button.image = image
            button.imagePosition = .imageLeading
            if model.showMenuBarDriveCount && mountedCount > 0 {
                button.title = " \(mountedCount)"
                button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            } else {
                button.title = ""
            }
            button.toolTip = Self.statusBarTooltip(mountedCount: mountedCount)
        }
    }

    private func finishTerminationIfReady() {
        guard terminationPending, !model.busy, !model.hasActiveEjections, !model.formattingRunning, !model.maintenanceRunning else { return }
        terminationPending = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            model.windowVisible = true
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            model.windowVisible = false
        }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            model.windowVisible = true
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === window && (model.hasUninterruptibleOperation || model.maintenanceRunning) {
            NSSound.beep()
            return false
        }
        if let sheet = sender.attachedSheet {
            sender.endSheet(sheet, returnCode: .cancel)
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            model.windowVisible = false
        }
        syncActivationPolicyAfterWindowClose()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.hasUninterruptibleOperation {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = model.formattingRunning
                ? L("ui.quit.formatting_title", "Drive formatting is in progress")
                : L("ui.quit.maintenance_title", "Drive verification or repair is in progress")
            alert.informativeText = L("ui.quit.body", "Wait for the operation to finish so you don't lose results or leave the drive in an inconsistent state.")
            alert.addButton(withTitle: L("ui.button.continue_working", "Continue Working"))
            show()
            _ = alert.runModal()
            return .terminateCancel
        }
        guard model.hasActiveEjections || model.busy || model.formattingRunning || model.maintenanceRunning else {
            model.prepareToQuit()
            return .terminateNow
        }
        terminationPending = true
        model.prepareToQuit()
        return .terminateLater
    }

    func snapshot() {
        guard let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
              CommandLine.arguments.count > index + 1,
              let view = window?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
        }
    }

    @objc func show() {
        model.windowVisible = true
        activateRegularWindow(window)
        model.schedule()
    }

    @objc func openSettingsWindow() {
        if settingsWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 560),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = L("ui.settings.title", "Settings")
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.minSize = NSSize(width: 540, height: 460)
            win.maxSize = NSSize(width: 660, height: 680)
            win.contentView = NSHostingView(
                rootView: SettingsView(
                    model: model,
                    onOpenOnboarding: { [weak self] in
                        self?.settingsWindow?.close()
                        self?.openOnboardingMenu()
                    },
                    showCloseButton: false
                )
            )
            win.center()
            win.setFrameAutosaveName("MountBridgeSettingsWindow")
            settingsWindow = win
        }
        settingsWindow?.title = L("ui.settings.title", "Settings")
        activateRegularWindow(settingsWindow)
    }

    @objc func openHelpWindow() {
        if helpWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 580),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = L("help.title", "MountBridge Help")
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.minSize = NSSize(width: 560, height: 460)
            win.maxSize = NSSize(width: 720, height: 720)
            win.contentView = NSHostingView(
                rootView: HelpView(
                    model: model,
                    onOpenOnboarding: { [weak self] in
                        self?.helpWindow?.close()
                        self?.openOnboardingMenu()
                    },
                    onOpenSettings: { [weak self] in
                        self?.helpWindow?.close()
                        self?.openSettingsWindow()
                    },
                    showCloseButton: false
                )
            )
            win.center()
            win.setFrameAutosaveName("MountBridgeHelpWindow")
            helpWindow = win
        }
        helpWindow?.title = L("help.title", "MountBridge Help")
        activateRegularWindow(helpWindow)
    }

    @objc func openAboutWindow() {
        if aboutWindow == nil {
            let controller = NSHostingController(rootView: AboutView(model: model))
            controller.sizingOptions = [.preferredContentSize]
            let win = NSWindow(contentViewController: controller)
            win.styleMask = [.titled, .closable, .resizable]
            win.title = L("ui.menu.about", "About MountBridge")
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.minSize = NSSize(width: 440, height: 400)
            win.maxSize = NSSize(width: 540, height: 680)
            win.center()
            win.setFrameAutosaveName("MountBridgeAboutWindow")
            aboutWindow = win
        }
        aboutWindow?.title = L("ui.menu.about", "About MountBridge")
        activateRegularWindow(aboutWindow)
    }

    @objc func copyDiagnosticsMenu() { model.copyDiagnostics() }
    @objc func exportDiagnosticsMenu() { model.exportDiagnostics() }

    @objc func openLicensesFolderMenu() {
        if let dir = Bundle.main.resourceURL?.appendingPathComponent("Licenses"),
           FileManager.default.fileExists(atPath: dir.path) {
            NSWorkspace.shared.open(dir)
            return
        }
        if let licenseFile = Bundle.main.url(forResource: "LICENSE", withExtension: nil) {
            NSWorkspace.shared.activateFileViewerSelecting([licenseFile])
            return
        }
        openAboutWindow()
    }

    @objc func openOnboardingMenu() {
        show()
        NotificationCenter.default.post(name: Notification.Name("MountBridgeShowOnboarding"), object: nil)
    }

    @objc func refreshMenu() { model.refresh(userInitiated: true) }
    @objc func ejectAllMenu() { model.ejectAll() }
    @objc func openLogMenu() { show(); NotificationCenter.default.post(name: Notification.Name("MountBridgeShowLog"), object: nil) }
    @objc func openDiskUtilityMenu() { model.utility() }
    @objc func toggleEjectOnSleepMenu() { model.ejectOnSleep.toggle() }
    @objc func toggleCleanJunkMenu() { model.cleanJunkBeforeEject.toggle() }
    @objc func toggleMenuBarCountMenu() { model.showMenuBarDriveCount.toggle() }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func openSelectedDriveMenu() {
        guard let v = model.selectedVolume, v.mounted, !model.isEjecting(v) else { return }
        model.open(v)
    }

    @objc func openSelectedTerminalMenu() {
        guard let v = model.selectedVolume, v.mounted, !model.isEjecting(v) else { return }
        model.openInTerminal(v)
    }

    @objc func copySelectedPathMenu() {
        guard let v = model.selectedVolume, v.mounted, !model.isEjecting(v) else { return }
        model.copyPath(v)
    }

    @objc func mountOrEnableWriteSelectedMenu() {
        guard let v = model.selectedVolume, !model.isDiskBusy(v.whole) else { return }
        if (!v.mounted && v.canMount) || (v.ntfs && !v.hasLegacyExport && v.mounted && v.readOnly && model.ntfsReady) {
            model.mount(v, readOnly: false)
        }
    }

    @objc func inspectSelectedDriveMenu() {
        guard let v = model.selectedVolume, !v.unpartitionedPlaceholder, !model.isDiskBusy(v.whole) else { return }
        show()
        NotificationCenter.default.post(name: Notification.Name("MountBridgeShowMaintenance"), object: v.identity)
    }

    @objc func formatSelectedMenu() {
        guard let v = model.selectedVolume, !model.isDiskBusy(v.whole), !model.legacyBlocksDrive(v.whole) else { return }
        show()
        NotificationCenter.default.post(name: Notification.Name("MountBridgeShowFormat"), object: v.whole)
    }

    @objc func toggleSelectedExcludeMenu() {
        guard let v = model.selectedVolume else { return }
        model.toggleExcludeWholeFromEjectAll(v.whole)
    }

    @objc func ejectSelectedDriveMenu() {
        guard let v = model.selectedVolume, !model.isDiskBusy(v.whole), !model.legacyBlocksDrive(v.whole) else { return }
        model.eject(v)
    }

    @objc func toggleExcludeMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String, let v = model.volumes.first(where: { $0.identity == id }) {
            model.toggleExcludeWholeFromEjectAll(v.whole)
        }
    }

    @objc func openMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String, let v = model.volumes.first(where: { $0.identity == id }) {
            model.open(v)
        }
    }

    @objc func openTerminalMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String, let v = model.volumes.first(where: { $0.identity == id }) {
            model.openInTerminal(v)
        }
    }

    @objc func copyPathMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String, let v = model.volumes.first(where: { $0.identity == id }) {
            model.copyPath(v)
        }
    }

    @objc func mountRWMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String, let v = model.volumes.first(where: { $0.identity == id }),
           v.canMount, !v.mounted || (v.ntfs && v.readOnly && model.ntfsReady) {
            model.mount(v, readOnly: false)
        }
    }

    @objc func mountROMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String, let v = model.volumes.first(where: { $0.identity == id }),
           v.canMount, !v.mounted {
            model.mount(v, readOnly: true)
        }
    }

    @objc func openMaintenanceMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String {
            show()
            NotificationCenter.default.post(name: Notification.Name("MountBridgeShowMaintenance"), object: id)
        }
    }

    @objc func openFormatMenu(_ item: NSMenuItem) {
        if let whole = item.representedObject as? String, !model.legacyBlocksDrive(whole) {
            show()
            NotificationCenter.default.post(name: Notification.Name("MountBridgeShowFormat"), object: whole)
        }
    }

    @objc func ejectMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? String, let v = model.volumes.first(where: { $0.identity == id }),
           !model.legacyBlocksDrive(v.whole) {
            model.eject(v)
        }
    }

    @objc func cancelEjectMenu(_ item: NSMenuItem) {
        if let whole = item.representedObject as? String {
            model.cancelEjection(whole)
        }
    }

    private func menuSymbol(_ name: String, accessibilityDescription: String? = nil) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)
        image?.isTemplate = true
        return image
    }

    static func menuDriveSubtitle(_ v: Volume, excludedFromEjectAll: Bool = false) -> String {
        var parts: [String] = [displayFilesystemLabel(v)]
        if excludedFromEjectAll {
            parts.append(L("menu.excluded_badge", "Pinned"))
        }
        if v.hasLegacyExport || v.hasConnectionIssue {
            parts.append(v.accessLabel)
        } else if v.locked {
            parts.append(L("access.locked", "Locked"))
        } else if !v.mounted {
            parts.append(L("access.unmounted", "Not Mounted"))
        } else if v.readOnly {
            parts.append(L("access.read_only", "Read-Only"))
        }
        if v.mounted, let avail = v.availableSpace, let total = v.totalCapacity, total > 0 {
            let availStr = ByteCountFormatter.string(fromByteCount: avail, countStyle: .decimal)
            parts.append(L("ui.storage.free_short", "%@ free", availStr))
        } else if v.size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: v.size, countStyle: .decimal))
        }
        return parts.joined(separator: " · ")
    }

    private func buildDriveSubmenu(for v: Volume) -> NSMenu {
        let sub = NSMenu()
        sub.autoenablesItems = false
        let diskBusy = model.isDiskBusy(v.whole)
        let driveBlocked = diskBusy || model.legacyBlocksDrive(v.whole)
        let isExcluded = model.isWholeExcludedFromEjectAll(v.whole)

        if v.mounted {
            let openItem = sub.addItem(withTitle: L("ui.button.open", "Open"), action: #selector(openMenu(_:)), keyEquivalent: "")
            openItem.target = self
            openItem.representedObject = v.identity
            openItem.image = menuSymbol("folder")
            openItem.isEnabled = !model.isEjecting(v) && !v.hasConnectionIssue

            let termItem = sub.addItem(withTitle: L("ui.menu.open_terminal", "Open in Terminal"), action: #selector(openTerminalMenu(_:)), keyEquivalent: "")
            termItem.target = self
            termItem.representedObject = v.identity
            termItem.image = menuSymbol("terminal")
            termItem.isEnabled = !model.isEjecting(v) && !v.hasConnectionIssue

            let copyPathItem = sub.addItem(withTitle: L("ui.menu.copy_path", "Copy Mount Path"), action: #selector(copyPathMenu(_:)), keyEquivalent: "")
            copyPathItem.target = self
            copyPathItem.representedObject = v.identity
            copyPathItem.image = menuSymbol("doc.on.doc")
            copyPathItem.isEnabled = !model.isEjecting(v)

            if v.ntfs && !v.hasLegacyExport && v.readOnly && model.ntfsReady {
                let enableWriteItem = sub.addItem(withTitle: L("ui.button.enable_write", "Enable Write"), action: #selector(mountRWMenu(_:)), keyEquivalent: "")
                enableWriteItem.target = self
                enableWriteItem.representedObject = v.identity
                enableWriteItem.image = menuSymbol("pencil.circle")
                enableWriteItem.isEnabled = !diskBusy
            }
            sub.addItem(.separator())
        } else if v.canMount {
            let mountItem = sub.addItem(withTitle: L("ui.button.mount", "Mount"), action: #selector(mountRWMenu(_:)), keyEquivalent: "")
            mountItem.target = self
            mountItem.representedObject = v.identity
            mountItem.image = menuSymbol("externaldrive.badge.plus")
            mountItem.isEnabled = !diskBusy

            let mountROItem = sub.addItem(withTitle: L("ui.button.read_only", "Read-Only"), action: #selector(mountROMenu(_:)), keyEquivalent: "")
            mountROItem.target = self
            mountROItem.representedObject = v.identity
            mountROItem.image = menuSymbol("eye")
            mountROItem.isEnabled = !diskBusy

            sub.addItem(.separator())
        } else if v.locked {
            let unlockItem = sub.addItem(withTitle: L("ui.button.unlock", "Unlock…"), action: #selector(openDiskUtilityMenu), keyEquivalent: "")
            unlockItem.target = self
            unlockItem.image = menuSymbol("lock.open")
            unlockItem.isEnabled = !diskBusy
            sub.addItem(.separator())
        }

        if !v.unpartitionedPlaceholder {
            let maintItem = sub.addItem(withTitle: model.maintenancePresentation(v).button, action: #selector(openMaintenanceMenu(_:)), keyEquivalent: "")
            maintItem.target = self
            maintItem.representedObject = v.identity
            maintItem.image = menuSymbol(model.maintenancePresentation(v).symbol)
            maintItem.toolTip = model.maintenancePresentation(v).help
            maintItem.isEnabled = !diskBusy
        }

        let excludeItem = sub.addItem(
            withTitle: L("menu.exclude_eject_all", "Exclude from Eject All"),
            action: #selector(toggleExcludeMenu(_:)),
            keyEquivalent: ""
        )
        excludeItem.target = self
        excludeItem.representedObject = v.identity
        excludeItem.state = isExcluded ? .on : .off
        excludeItem.image = menuSymbol(isExcluded ? "pin.fill" : "pin")

        let formatItem = sub.addItem(withTitle: L("ui.menu.format_disk", "Format Disk %@…", v.whole), action: #selector(openFormatMenu(_:)), keyEquivalent: "")
        formatItem.target = self
        formatItem.representedObject = v.whole
        formatItem.image = menuSymbol("externaldrive.badge.plus")
        formatItem.isEnabled = !driveBlocked

        sub.addItem(.separator())

        let ejectItem = sub.addItem(
            withTitle: model.isEjecting(v) ? L("ui.button.ejecting", "Ejecting…") : L("ui.button.eject", "Eject Drive"),
            action: #selector(ejectMenu(_:)),
            keyEquivalent: ""
        )
        ejectItem.target = self
        ejectItem.representedObject = v.identity
        ejectItem.image = menuSymbol("eject.fill")
        ejectItem.isEnabled = !driveBlocked

        return sub
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === statusMenu {
            status?.menu = nil
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === drivesMenu {
            updateDrivesMenuItems()
            return
        }

        menu.removeAllItems()
        menu.autoenablesItems = false

        let open = menu.addItem(withTitle: L("ui.menu.open_app", "Open MountBridge"), action: #selector(show), keyEquivalent: "")
        open.target = self
        open.image = menuSymbol("macwindow")

        let refreshItem = menu.addItem(withTitle: L("ui.menu.refresh_list", "Refresh Drives"), action: #selector(refreshMenu), keyEquivalent: "r")
        refreshItem.target = self
        refreshItem.image = menuSymbol("arrow.clockwise")
        refreshItem.isEnabled = !model.globalBusy && !model.refreshing

        menu.addItem(.separator())

        if model.formattingRunning {
            let f = menu.addItem(withTitle: L("ui.menu.formatting_active", "Formatting a drive…"), action: nil, keyEquivalent: "")
            f.image = menuSymbol("externaldrive.badge.plus")
            f.isEnabled = false
            menu.addItem(.separator())
        }

        let activeEjects = model.ejections.values.filter(\.running).sorted { $0.whole < $1.whole }
        if !activeEjects.isEmpty {
            for card in activeEjects {
                let c = menu.addItem(
                    withTitle: L("ui.menu.cancel_eject", "Cancel Ejection of %@ (%@)", card.name, card.whole),
                    action: #selector(cancelEjectMenu(_:)),
                    keyEquivalent: ""
                )
                c.target = self
                c.representedObject = card.whole
                c.image = menuSymbol("xmark.circle")
            }
            menu.addItem(.separator())
        }

        // Single clean, non-duplicated Drives list with rich per-drive submenus
        if model.volumes.isEmpty {
            let emptyItem = menu.addItem(withTitle: L("ui.menu.no_drives", "No external drives found"), action: nil, keyEquivalent: "")
            emptyItem.image = menuSymbol("externaldrive")
            emptyItem.isEnabled = false
        } else {
            var nameCounts: [String: Int] = [:]
            var wholeNameCounts: [String: Int] = [:]
            for v in model.volumes {
                nameCounts[v.name, default: 0] += 1
                wholeNameCounts["\(v.name)|\(v.whole)", default: 0] += 1
            }

            for v in model.volumes {
                let displayName: String
                if (wholeNameCounts["\(v.name)|\(v.whole)"] ?? 0) > 1 {
                    displayName = "\(v.name) (\(v.id))"
                } else if (nameCounts[v.name] ?? 0) > 1 {
                    displayName = "\(v.name) (\(v.whole))"
                } else {
                    displayName = v.name
                }
                let subtitle = Self.menuDriveSubtitle(v, excludedFromEjectAll: model.isWholeExcludedFromEjectAll(v.whole))
                let iconStyle = volumeCardIconStyle(v, healthKind: model.healthReports[v.identity]?.kind)
                let primaryAction = v.mounted ? #selector(openMenu(_:)) : #selector(ejectMenu(_:))
                let item = NSMenuItem(title: displayName, action: primaryAction, keyEquivalent: "")
                if #available(macOS 14.4, *) {
                    item.subtitle = subtitle
                } else {
                    item.title = "\(displayName) — \(subtitle)"
                }
                item.target = self
                item.representedObject = v.identity
                item.image = menuSymbol(iconStyle.symbol, accessibilityDescription: displayName)
                item.submenu = buildDriveSubmenu(for: v)
                item.isEnabled = true
                menu.addItem(item)
            }

            if !model.diskGroups.isEmpty {
                menu.addItem(.separator())
                let ejectAllItem = menu.addItem(
                    withTitle: L("ui.menu.eject_all", "Eject All Drives"),
                    action: #selector(ejectAllMenu),
                    keyEquivalent: "e"
                )
                ejectAllItem.keyEquivalentModifierMask = [.command, .shift]
                ejectAllItem.target = self
                ejectAllItem.image = menuSymbol("eject.fill")
                ejectAllItem.isEnabled = model.hasEjectableDrives
            }
        }

        menu.addItem(.separator())

        // Quick checkmark toggles
        let sleepToggle = menu.addItem(
            withTitle: L("ui.menu.auto_eject_sleep", "Auto-Eject on Sleep"),
            action: #selector(toggleEjectOnSleepMenu),
            keyEquivalent: ""
        )
        sleepToggle.target = self
        sleepToggle.state = model.ejectOnSleep ? .on : .off

        let cleanJunkToggle = menu.addItem(
            withTitle: L("ui.menu.clean_metadata", "Clean .DS_Store Before Ejecting"),
            action: #selector(toggleCleanJunkMenu),
            keyEquivalent: ""
        )
        cleanJunkToggle.target = self
        cleanJunkToggle.state = model.cleanJunkBeforeEject ? .on : .off

        menu.addItem(.separator())

        let diskUtilityItem = menu.addItem(
            withTitle: L("ui.menu.open_disk_utility", "Open Disk Utility"),
            action: #selector(openDiskUtilityMenu),
            keyEquivalent: ""
        )
        diskUtilityItem.target = self
        diskUtilityItem.image = menuSymbol("internaldrive")

        if MainView.shouldShowStatusBanner(
            message: model.message,
            warning: model.warning,
            initialized: model.initialized,
            busy: model.busy || model.hasActiveEjections,
            refreshing: model.refreshing
        ) {
            menu.addItem(.separator())
            let state = menu.addItem(withTitle: Self.truncatedStatusMessage(model.message, limit: 100), action: nil, keyEquivalent: "")
            state.isEnabled = false
        }

        menu.addItem(.separator())
        let settingsItem = menu.addItem(withTitle: L("ui.menu.settings", "Settings…"), action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.image = menuSymbol("gearshape")
        let wizardItem = menu.addItem(withTitle: L("ui.menu.setup_wizard", "NTFS Setup Wizard…"), action: #selector(openOnboardingMenu), keyEquivalent: "")
        wizardItem.target = self
        wizardItem.image = menuSymbol("wand.and.stars")
        let helpMenuItem = menu.addItem(withTitle: L("ui.menu.help_guide", "MountBridge Help & Shortcuts"), action: #selector(openHelpWindow), keyEquivalent: "?")
        helpMenuItem.target = self
        helpMenuItem.image = menuSymbol("questionmark.circle")
        let aboutMenuItem = menu.addItem(withTitle: L("ui.menu.about", "About MountBridge"), action: #selector(openAboutWindow), keyEquivalent: "")
        aboutMenuItem.target = self
        aboutMenuItem.image = menuSymbol("info.circle")
        menu.addItem(.separator())

        let q = menu.addItem(
            withTitle: model.hasUninterruptibleOperation
                ? L("ui.menu.quit_unavailable", "Quit unavailable during active operation")
                : L("ui.menu.quit", "Quit MountBridge"),
            action: #selector(quit),
            keyEquivalent: "q"
        )
        q.target = self
        q.isEnabled = !model.hasUninterruptibleOperation
    }

    static func truncatedStatusMessage(_ message: String, limit: Int = 100) -> String {
        let singleLine = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit, limit > 1 else {
            return singleLine
        }
        let budget = limit - 1
        let cutoff = singleLine.index(singleLine.startIndex, offsetBy: budget)
        if singleLine[cutoff].isWhitespace {
            return String(singleLine[..<cutoff]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        let candidate = singleLine[..<cutoff]
        if let lastSpace = candidate.lastIndex(where: { $0.isWhitespace }), lastSpace > candidate.startIndex {
            let trimmed = candidate[..<lastSpace].trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed + "…"
            }
        }
        return String(candidate).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

#if !UI_TEST
@main struct MountBridge {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains(where: { $0.hasPrefix("--ntfs-") }) {
            let reply = ntfsCommand(args)
            guard let data = try? JSONEncoder().encode(reply) else { exit(1) }
            print(String(decoding: data, as: UTF8.self))
            exit(reply.ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--disable-login") {
            do {
                try SMAppService.mainApp.unregister()
            } catch {
                fputs(error.localizedDescription + "\n", stderr)
                exit(1)
            }
            return
        }
        if CommandLine.arguments.contains("--diagnostics") {
            print("version=\(AppIdentity.displayVersion)")
            print("login_status=\(SMAppService.mainApp.status.rawValue)")
            print("automount=\(UserDefaults.standard.object(forKey: "auto") as? Bool ?? false)")
            print("eject_on_sleep=\(UserDefaults.standard.bool(forKey: "ejectOnSleep"))")
            print("clean_junk_before_eject=\(cleanJunkBeforeEjectEnabled)")
            print("ntfs_cache_mode=\(NTFSCacheMode.preferred.rawValue)")
            let ntfs = ntfsServiceStatus()
            print("ntfs_write_service_ready=\(ntfs.ok)")
            print("ntfs_status=\(ntfs.message)")
            print("ntfs_formatter_available=\(bundledFormatPaths() != nil)")
            print("eject_wait_seconds=600")
            print("ntfs_backend=\(ntfs.backendKind ?? detectedNTFSBackendKind())")
            let data = try! JSONEncoder().encode(Inventory.read())
            print(String(data: data, encoding: .utf8)!)
            return
        }
        if CommandLine.arguments.contains("--inventory") {
            let d = try! JSONEncoder().encode(Inventory.read())
            print(String(data: d, encoding: .utf8)!)
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif
