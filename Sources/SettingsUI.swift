// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case ejection
    case ntfs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general:
            return L("settings.tab.general", "General")
        case .ejection:
            return L("settings.tab.ejection", "Ejection & Sleep")
        case .ntfs:
            return L("settings.tab.ntfs", "NTFS & Safety")
        }
    }

    var symbol: String {
        switch self {
        case .general:
            return "gearshape"
        case .ejection:
            return "eject.circle"
        case .ntfs:
            return "externaldrive.badge.checkmark"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: SettingsTab
    @State private var newBundleID: String = ""
    @State private var installedTerminals: [TerminalAppChoice] = []
    @State private var pruningUndo = false
    @State private var pruneUndoResult: (ok: Bool, message: String)? = nil
    var onOpenOnboarding: (() -> Void)? = nil
    var showCloseButton: Bool = true

    init(
        model: Model,
        initialTab: SettingsTab = .general,
        onOpenOnboarding: (() -> Void)? = nil,
        showCloseButton: Bool = true
    ) {
        self.model = model
        _selectedTab = State(initialValue: initialTab)
        self.onOpenOnboarding = onOpenOnboarding
        self.showCloseButton = showCloseButton
    }

    private var customProtectedIDs: [String] {
        model.protectedBundleIDs.filter { !BlockerProtection.defaultBundleIDs.contains($0) }.sorted()
    }

    private var runningAppCandidates: [(name: String, bundleID: String)] {
        let excluded = Set(model.protectedBundleIDs)
            .union(BlockerProtection.defaultBundleIDs)
            .union([AppIdentity.bundleIdentifier, Bundle.main.bundleIdentifier ?? ""])
        var seen = Set<String>()
        var items: [(name: String, bundleID: String)] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bid = app.bundleIdentifier, !bid.isEmpty, !excluded.contains(bid), !seen.contains(bid) else {
                continue
            }
            seen.insert(bid)
            items.append((app.localizedName ?? bid, bid))
        }
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let _ = model.languageVersion
        VStack(alignment: .leading, spacing: 0) {
            // Top Header & Tab Bar
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.teal)
                        .accessibilityHidden(true)
                    Text(L("ui.settings.title", "Settings"))
                        .font(.title2.bold())
                    Spacer()
                }

                MountBridgeTabBar(
                    items: [
                        MountBridgeTabItem(
                            tab: SettingsTab.general,
                            title: SettingsTab.general.title,
                            symbol: SettingsTab.general.symbol,
                            shortcutDigit: "1"
                        ),
                        MountBridgeTabItem(
                            tab: SettingsTab.ejection,
                            title: SettingsTab.ejection.title,
                            symbol: SettingsTab.ejection.symbol,
                            shortcutDigit: "2"
                        ),
                        MountBridgeTabItem(
                            tab: SettingsTab.ntfs,
                            title: SettingsTab.ntfs.title,
                            symbol: SettingsTab.ntfs.symbol,
                            shortcutDigit: "3"
                        ),
                    ],
                    selection: $selectedTab
                )
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedTab {
                    case .general:
                        generalTab
                    case .ejection:
                        ejectionTab
                    case .ntfs:
                        ntfsTab
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            HStack {
                Text("MountBridge \(AppIdentity.displayVersion)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                if showCloseButton {
                    Button(L("ui.button.done", "Done")) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 540, idealWidth: 600, maxWidth: 660, minHeight: 460, idealHeight: 600, maxHeight: 720)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
        .onAppear {
            model.loginStatus()
            model.reloadProtectedBundleIDs()
            DispatchQueue.global(qos: .userInitiated).async {
                let terminals = PreferredTerminal.installedTerminals()
                DispatchQueue.main.async {
                    installedTerminals = terminals
                    if model.preferredTerminalBundleID != PreferredTerminal.autoValue,
                       !terminals.contains(where: { $0.id == model.preferredTerminalBundleID }) {
                        model.preferredTerminalBundleID = PreferredTerminal.autoValue
                    }
                }
            }
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        Text(L("ui.settings.language", "Language"))
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Picker(
                            L("ui.settings.language", "Language"),
                            selection: Binding(
                                get: { model.appLanguage },
                                set: { model.setLanguage($0) }
                            )
                        ) {
                            ForEach(AppLanguage.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        .id(model.languageVersion)
                        .labelsHidden()
                        .frame(width: 220)
                    }
                    Text(L("settings.general.language_hint", "Changes apply immediately across all MountBridge windows and menus."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 11) {
                    VStack(alignment: .leading, spacing: 6) {
                        settingsToggleRow(
                            title: L("ui.settings.launch_at_login", "Launch at Login"),
                            subtitle: L("settings.general.login_hint", "Start MountBridge quietly in the menu bar when you sign in to macOS."),
                            isOn: Binding(
                                get: { model.loginEnabled },
                                set: { _ in model.toggleLogin() }
                            )
                        )

                        if model.loginRequiresApproval {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                Text(model.login)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                Button(L("settings.general.login_open_settings", "Open Login Items…")) {
                                    HelperServiceManager.openSystemSettings()
                                }
                                .controlSize(.mini)
                            }
                            .padding(.top, 2)
                        }
                    }

                    Divider()

                    settingsToggleRow(
                        title: L("ui.settings.automount", "Automatically mount new external drives"),
                        subtitle: L("settings.general.automount_hint", "Automatically mounts external drives and upgrades NTFS drives to read & write when connected."),
                        isOn: $model.auto
                    )
                    .onChange(of: model.auto) { _, enabled in
                        if enabled {
                            model.mountQueue = AutoMountQueue()
                            model.schedule()
                        }
                    }

                    Divider()

                    settingsToggleRow(
                        title: L("settings.menubar_count", "Show mounted drive count in menu bar"),
                        subtitle: L("settings.menubar_count_hint", "Displays a compact badge next to the menu bar icon whenever external drives are mounted."),
                        isOn: $model.showMenuBarDriveCount
                    )
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    let autoName = installedTerminals.first.map { PreferredTerminal.displayName(for: $0) }
                        ?? PreferredTerminal.localizedDefaultTerminalName()
                    HStack(alignment: .center, spacing: 12) {
                        Text(L("settings.general.terminal", "Preferred Terminal"))
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Picker(
                            L("settings.general.terminal", "Preferred Terminal"),
                            selection: $model.preferredTerminalBundleID
                        ) {
                            Text(L("settings.general.terminal_auto", "Auto-detect (%@)", autoName))
                                .tag(PreferredTerminal.autoValue)
                            ForEach(installedTerminals) { choice in
                                Text(PreferredTerminal.displayName(for: choice)).tag(choice.id)
                            }
                        }
                        .id(model.languageVersion)
                        .labelsHidden()
                        .frame(width: 220)
                    }
                    Text(L("settings.general.terminal_hint", "Used when choosing \"Open in Terminal\" from a drive's actions menu."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let onOpenOnboarding {
                HStack {
                    Spacer()
                    Button {
                        onOpenOnboarding()
                    } label: {
                        Label(L("ui.button.setup_wizard", "NTFS Setup Wizard…"), systemImage: "wand.and.stars")
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Ejection & Sleep Tab

    private var ejectionTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    settingsToggleRow(
                        title: L("settings.ejection.sleep_toggle", "Auto-eject external drives on Mac sleep & remount on wake"),
                        subtitle: L("settings.ejection.sleep_hint", "Prevents \"Disk Not Ejected Properly\" warnings on laptops and USB-C hubs during sleep."),
                        isOn: $model.ejectOnSleep
                    )

                    Divider()

                    settingsToggleRow(
                        title: L("ui.settings.clean_mac_junk", "Clean macOS metadata (.DS_Store, ._*) before ejecting"),
                        subtitle: L("settings.ejection.junk_hint", "Safely removes Finder and Spotlight metadata (.DS_Store, ._*, .Spotlight-V100, .Trashes, .fseventsd) right before ejecting without following symlinks."),
                        isOn: $model.cleanJunkBeforeEject
                    )

                    Divider()

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("settings.global_hotkey", "Global shortcut for Eject All"))
                                .font(.system(size: 13, weight: .medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(L("settings.global_hotkey_hint", "Safely ejects all non-pinned external drives from any app without Accessibility permission."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if model.globalHotKeyConflict {
                                HStack(alignment: .top, spacing: 5) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .padding(.top, 1)
                                        .accessibilityHidden(true)
                                    Text(L("settings.global_hotkey_conflict", "This shortcut is already used by another app or macOS. Choose a different shortcut."))
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.top, 2)
                            }
                        }
                        Spacer(minLength: 12)
                        Picker(
                            L("settings.global_hotkey", "Global shortcut for Eject All"),
                            selection: $model.globalEjectHotKey
                        ) {
                            ForEach(GlobalHotKeyPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                        .id(model.languageVersion)
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    settingsToggleRow(
                        title: L("ui.settings.close_blockers", "Quit apps blocking safe ejection"),
                        subtitle: L("settings.ejection.blockers_hint", "Asks blocking apps to quit normally (never force-quits automatically) and gently stops user background processes holding the drive."),
                        isOn: $model.closeBlockers
                    )

                    Text(L("settings.ejection.force_stop_note", "If an app does not release the drive, you can use “Force Stop & Eject…” directly on the ejection card. MountBridge never force-unmounts a drive and always flushes disk buffers cleanly."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(L("ui.settings.protected_apps", "Protected apps (never quit on eject)"))
                                .font(.headline)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Menu {
                                let candidates = runningAppCandidates
                                if candidates.isEmpty {
                                    Text(L("settings.ejection.no_running_apps", "No other regular apps running"))
                                } else {
                                    let nameCounts = Dictionary(grouping: candidates, by: \.name).mapValues(\.count)
                                    ForEach(candidates, id: \.bundleID) { candidate in
                                        let label = (nameCounts[candidate.name] ?? 0) > 1
                                            ? "\(candidate.name) (\(candidate.bundleID))"
                                            : candidate.name
                                        Button(label) {
                                            model.addProtectedBundleID(candidate.bundleID)
                                        }
                                    }
                                }
                                Divider()
                                Button {
                                    chooseProtectedApplication()
                                } label: {
                                    Label(L("settings.choose_app", "Choose Application…"), systemImage: "folder")
                                }
                            } label: {
                                Text(L("settings.ejection.add_app", "Add App…"))
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }

                        Text(L("settings.ejection.protected_hint", "Apps listed here will never be asked to quit during ejection."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        VStack(spacing: 6) {
                            ForEach(Array(BlockerProtection.defaultBundleIDs).sorted(), id: \.self) { defaultID in
                                HStack(spacing: 10) {
                                    protectedAppIcon(bundleID: defaultID)
                                    protectedAppLabel(bundleID: defaultID)
                                    Spacer(minLength: 8)
                                    HStack(spacing: 4) {
                                        Image(systemName: "lock.fill")
                                            .font(.caption2)
                                            .accessibilityHidden(true)
                                        Text(L("settings.ejection.always_protected", "Always Protected"))
                                            .font(.caption2)
                                    }
                                    .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(MountBridgeCardBorder(cornerRadius: 8))
                            }

                            ForEach(customProtectedIDs, id: \.self) { bundleID in
                                HStack(spacing: 10) {
                                    protectedAppIcon(bundleID: bundleID)
                                    protectedAppLabel(bundleID: bundleID)
                                    Spacer(minLength: 8)
                                    Button {
                                        model.removeProtectedBundleID(bundleID)
                                    } label: {
                                        Image(systemName: "minus.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(
                                        L(
                                            "settings.ejection.remove_a11y",
                                            "Remove %@ from protected apps",
                                            Self.resolvedAppDisplayName(for: bundleID) ?? bundleID
                                        )
                                    )
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(MountBridgeCardBorder(cornerRadius: 8))
                            }
                        }

                        let trimmedBundleID = newBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        let bundleIDValid = Self.isValidBundleID(trimmedBundleID)
                        HStack(spacing: 8) {
                            TextField(
                                L("settings.ejection.bundle_id_placeholder", "App identifier (e.g. com.company.App)"),
                                text: $newBundleID
                            )
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addTypedBundleID() }

                            Button(L("settings.ejection.add_button", "Add")) {
                                addTypedBundleID()
                            }
                            .controlSize(.small)
                            .disabled(!bundleIDValid)
                        }
                        .padding(.top, 2)

                        if !trimmedBundleID.isEmpty && !bundleIDValid {
                            HStack(spacing: 5) {
                                Image(systemName: "info.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                Text(L("settings.ejection.bundle_id_invalid", "Enter a valid app identifier (e.g. com.company.App)."))
                                    .font(.caption2)
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - NTFS & Storage Safety Tab

    private var ntfsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("ui.settings.cache_mode", "NTFS Write Cache Mode"))
                        .font(.headline)

                    Picker(
                        L("ui.settings.cache_mode", "NTFS Write Cache Mode"),
                        selection: model.ntfsBackendKind == NTFSBackendKind.localNFS ? .constant(.safe) : $model.ntfsCacheMode
                    ) {
                        ForEach(NTFSCacheMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .id(model.languageVersion)
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    .disabled(model.ntfsBackendKind == NTFSBackendKind.localNFS)

                    HStack(alignment: .top, spacing: 6) {
                        if model.effectiveNTFSCacheMode == .fast {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                        }
                        Text(
                            model.effectiveNTFSCacheMode == .safe
                                ? L("settings.ntfs.cache_safe_desc", "Safe (Recommended) — flushes writes strictly to disk for maximum power-loss durability.")
                                : L("settings.ntfs.cache_fast_desc", "Fast Write-Back — improves write speed on USB hard drives using write-back caching. Always eject safely before unplugging.")
                        )
                        .font(.caption)
                        .foregroundStyle(model.effectiveNTFSCacheMode == .fast ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(L("settings.ntfs.cache_applies_hint", "Applies to newly mounted NTFS volumes."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("settings.ntfs.undo_title", "Journal Recovery Backups"))
                        .font(.headline)
                    Text(L("settings.ntfs.undo_desc", "When MountBridge replays an interrupted Windows NTFS journal, it stores original bytes in an undo journal. Clean up old journals to free space."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button(L("ui.button.prune_undo", "Clean Old Undo Journals")) {
                            guard !pruningUndo, !model.globalBusy else { return }
                            pruningUndo = true
                            pruneUndoResult = nil
                            model.pruneUndoJournals { reply in
                                pruningUndo = false
                                pruneUndoResult = (ok: reply.ok, message: reply.message)
                            }
                        }
                        .controlSize(.small)
                        .disabled(pruningUndo || model.globalBusy || !model.ntfsConfigured)

                        if pruningUndo {
                            ProgressView()
                                .controlSize(.small)
                            Text(L("ui.msg.pruning_undo", "Cleaning old NTFS undo journals…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.top, 2)

                    if let result = pruneUndoResult {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(result.ok ? Color.teal : Color.orange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(result.message)
                                .font(.caption)
                                .foregroundStyle(result.ok ? Color.secondary : Color.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: model.ntfsReady ? "checkmark.seal.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(model.ntfsReady ? Color.teal : Color.orange)
                                .accessibilityHidden(true)
                            Text(L("settings.ntfs.service_section", "NTFS Write Service"))
                                .foregroundStyle(.primary)
                        }
                        .font(.headline)
                        Spacer()
                        if let onOpenOnboarding {
                            Button(L("ui.button.setup_wizard", "NTFS Setup Wizard…")) {
                                onOpenOnboarding()
                            }
                            .controlSize(.small)
                        }
                    }
                    Text(model.ntfsStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    DisclosureGroup(L("ui.disclosure.technical_details", "Technical Details")) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("settings.ntfs.backend_label", "Detected Engine: %@", model.ntfsBackendDisplayName))
                                .font(.caption)
                            if model.guardLogExists {
                                Button(L("ui.button.open_guard_log", "Open Guard Log")) {
                                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Library/Logs/MountBridge/guard.log"))
                                }
                                .controlSize(.mini)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func settingsToggleRow(
        title: String,
        subtitle: String? = nil,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(.teal)
                .controlSize(.small)
                .accessibilityLabel(title)
        }
    }

    @ViewBuilder
    private func protectedAppIcon(bundleID: String) -> some View {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(MountBridgeCardBorder(cornerRadius: 12))
    }

    static func resolvedAppDisplayName(for bundleID: String) -> String? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let display = FileManager.default.displayName(atPath: url.path)
            let stripped = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
            if !stripped.isEmpty {
                return stripped
            }
        }
        if bundleID == "com.apple.finder" {
            return "Finder"
        }
        return nil
    }

    @ViewBuilder
    private func protectedAppLabel(bundleID: String) -> some View {
        if let appName = Self.resolvedAppDisplayName(for: bundleID) {
            VStack(alignment: .leading, spacing: 1) {
                Text(appName)
                    .font(.system(size: 12.5, weight: .medium))
                Text(bundleID)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(bundleID)
                .font(.system(size: 12, design: .monospaced))
        }
    }

    static func isValidBundleID(_ raw: String) -> Bool {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              cleaned.contains("."),
              !cleaned.hasPrefix("."),
              !cleaned.hasSuffix("."),
              !cleaned.contains(".."),
              cleaned.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }) else {
            return false
        }
        return true
    }

    private func chooseProtectedApplication() {
        let panel = NSOpenPanel()
        panel.title = L("settings.choose_app", "Choose Application…")
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let rawID = Bundle(url: url)?.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isValidBundleID(rawID) {
            model.addProtectedBundleID(rawID)
        }
    }

    private func addTypedBundleID() {
        let cleaned = newBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidBundleID(cleaned) else {
            return
        }
        model.addProtectedBundleID(cleaned)
        newBundleID = ""
    }
}
