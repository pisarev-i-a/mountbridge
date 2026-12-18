// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

struct OnboardingEnvironmentSnapshot: Equatable {
    var fskitEmbedded: Bool
    var fuseTPath: String?
    var backendKind: String
    var helperServiceStatus: HelperServiceStatus
    var isDeveloperIDSigned: Bool = AppIdentity.isDeveloperIDSigned
    var osSupportsFSKit: Bool = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
    )
    var localBridgeReady: Bool = ntfsUsesLocalBridge
    var hasLocalDriverBinary: Bool = Self.detectLocalDriverBinary()
    var runningFromApplications: Bool = Self.detectRunningFromApplications()
    var fskitEnabled: Bool = false

    var fskitImmediatelyReady: Bool {
        fskitEmbedded && osSupportsFSKit && isDeveloperIDSigned
    }

    var isFSKitActive: Bool {
        fskitImmediatelyReady && fskitEnabled
    }

    var usesSMAppServiceRegistration: Bool {
        isDeveloperIDSigned && helperServiceStatus != .notFound
    }

    /// Lightweight initial placeholder with zero filesystem, Security, or SMAppService syscalls.
    static var initialPlaceholder: OnboardingEnvironmentSnapshot {
        OnboardingEnvironmentSnapshot(
            fskitEmbedded: false,
            fuseTPath: nil,
            backendKind: NTFSBackendKind.none,
            helperServiceStatus: .notRegistered,
            isDeveloperIDSigned: false,
            osSupportsFSKit: ProcessInfo.processInfo.isOperatingSystemAtLeast(
                OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
            ),
            localBridgeReady: false,
            hasLocalDriverBinary: false,
            runningFromApplications: true,
            fskitEnabled: false
        )
    }

    /// Bundled files only describe what the installer can provide. Privileged
    /// execution still requires the separately verified, root-owned payload.
    static func bundledBridgeAvailable(in directory: String?) -> Bool {
        guard let directory else { return false }
        if hasOpenNTFSBridge(helperDir: directory, runningAsRoot: false) { return true }
        return ["bin/mb-guard", "bin/ntfs-3g-nfs", "bin/ntfs-3g-nfs.bin", "bin/go-nfsv4",
                "lib/libfuse-t-1.2.7.dylib", "lib/libmbcache.dylib"].allSatisfy {
            FileManager.default.isReadableFile(atPath: directory + "/" + $0)
        }
    }

    static func detectLocalDriverBinary() -> Bool {
        let installedDriver = helperDirectory + "/bin/ntfs-3g-nfs.bin"
        if FileManager.default.isExecutableFile(atPath: installedDriver) {
            return true
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("NTFSPayload/bin/ntfs-3g-nfs.bin").path,
           FileManager.default.isExecutableFile(atPath: bundled) {
            return true
        }
        return false
    }

    static func detectRunningFromApplications() -> Bool {
        let path = Bundle.main.bundleURL.standardizedFileURL.path
        return path == "/Applications/MountBridge.app" || !path.hasSuffix(".app")
    }

    static func detectFSKitExtensionEnabled() -> Bool {
        var identifiers: Set<String> = [
            "io.github.mountbridge.fskit.ntfs",
            "local.mountbridge.fskit.ntfs",
        ]
        let appID = AppIdentity.bundleIdentifier
        if appID.hasSuffix(".app") {
            let prefix = String(appID.dropLast(4))
            if !prefix.isEmpty {
                identifiers.insert(prefix + ".fskit.ntfs")
            }
        }
        let result = run("/usr/bin/pluginkit", ["-m", "-p", "com.apple.fskit.fsmodule"], timeout: 5)
        guard result.code == 0, !result.timedOut else { return false }
        for line in result.text.components(separatedBy: .newlines) {
            guard line.hasPrefix("+") else { continue }
            let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { continue }
            let token = rest.split(whereSeparator: { $0 == "(" || $0.isWhitespace }).first.map(String.init) ?? ""
            if identifiers.contains(token) {
                return true
            }
        }
        return false
    }

    static func live() -> OnboardingEnvironmentSnapshot {
        let embedded = fskitExtensionEmbedded()
        let osOK = ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        )
        let devID = AppIdentity.isDeveloperIDSigned
        let enabled = (embedded && osOK && devID) ? detectFSKitExtensionEnabled() : false
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("NTFSPayload").path
        let openNFS = bundled.map { hasOpenNTFSBridge(helperDir: $0, runningAsRoot: false) } ?? false
        return OnboardingEnvironmentSnapshot(
            fskitEmbedded: embedded,
            fuseTPath: openNFS ? nil : discoverFuseTServer(),
            backendKind: openNFS ? NTFSBackendKind.localNFS : detectedNTFSBackendKind(),
            helperServiceStatus: HelperServiceManager.status(),
            isDeveloperIDSigned: devID,
            osSupportsFSKit: osOK,
            localBridgeReady: ntfsUsesLocalBridge || bundledBridgeAvailable(
                in: Bundle.main.resourceURL?.appendingPathComponent("NTFSPayload").path
            ),
            hasLocalDriverBinary: detectLocalDriverBinary(),
            runningFromApplications: detectRunningFromApplications(),
            fskitEnabled: enabled
        )
    }
}

struct OnboardingView: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var step: Int
    @State private var env: OnboardingEnvironmentSnapshot
    @State private var copiedCommand = false
    @State private var copiedServicePath = false
    @State private var registrationError: String? = nil
    @State private var installingService = false
    @State private var installFeedbackError: String? = nil
    @State private var pollingInFlight = false
    private let staticPreview: Bool

    private let brewCommand = "brew install --cask fuse-t"
    private let fuseTReleasesURL = URL(string: "https://github.com/macos-fuse-t/fuse-t/releases")!

    init(
        model: Model,
        initialStep: Int = 0,
        previewSnapshot: OnboardingEnvironmentSnapshot? = nil
    ) {
        self.model = model
        self.staticPreview = previewSnapshot != nil
        _step = State(initialValue: max(0, min(2, initialStep)))
        _env = State(initialValue: previewSnapshot ?? OnboardingEnvironmentSnapshot.initialPlaceholder)
    }

    private var fskitActive: Bool {
        env.backendKind != NTFSBackendKind.localNFS && env.fskitImmediatelyReady
            && (env.fskitEnabled || (model.ntfsReady && model.ntfsBackendKind == NTFSBackendKind.fskit))
    }

    private var engineReady: Bool {
        fskitActive || env.localBridgeReady
    }

    private var serviceReady: Bool {
        model.ntfsConfigured && !model.ntfsOutdated
    }

    private var hasConfirmedWriter: Bool {
        fdaReady && model.volumes.contains { v in
            v.ntfs && !v.hasLegacyExport && v.mounted && v.accessKnown && !v.readOnly
                && (isValidNTFSMountPath(v.mount, for: v) || v.fs.lowercased() == "mbntfs")
        }
    }

    private var fdaReady: Bool {
        model.ntfsReady && !model.ntfsPermissionRequired
    }

    private var shouldPoll: Bool {
        guard !staticPreview else { return false }
        if step == 1 && env.helperServiceStatus == .requiresApproval {
            return true
        }
        if step == 2 && !fdaReady && serviceReady {
            return true
        }
        return false
    }

    private var pollKey: String {
        "\(step)-\(shouldPoll)"
    }

    var body: some View {
        let _ = model.languageVersion
        VStack(alignment: .leading, spacing: 0) {
            // Header + 3-Step Indicator
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    AppBrandIconView(size: 44)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("ui.onboarding.welcome.title", "Welcome to MountBridge"))
                            .font(.title2.bold())
                        Text(L("onboarding.step_counter", "Step %d of 3", step + 1))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                stepProgressBar
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch step {
                    case 0:
                        stepOneEngineView
                    case 1:
                        stepTwoServiceView
                    default:
                        stepThreeFDAView
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(step)

            Divider()

            // Pinned Bottom Footer
            HStack(spacing: 10) {
                if step < 2 || !serviceReady {
                    Button(L("ui.onboarding.skip", "Set Up Later")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(installingService)
                }

                Spacer()

                if step > 0 {
                    Button(L("onboarding.back", "Back")) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            step = max(0, step - 1)
                        }
                    }
                }

                if step < 2 {
                    Button(L("ui.onboarding.continue", "Continue")) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            step = min(2, step + 1)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                    .keyboardShortcut(.defaultAction)
                    .disabled(installingService || (step == 1 && !serviceReady))
                } else {
                    Button(L("onboarding.finish", "Finish")) {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!serviceReady || installingService)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 540, idealWidth: 600, maxWidth: 660, minHeight: 420, idealHeight: step == 2 ? 645 : 450, maxHeight: 700)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
        .task {
            guard !staticPreview else { return }
            await refreshEnvironmentAsync()
            await pollFDAStatusAsync()
        }
        .task(id: pollKey) {
            guard shouldPoll else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { break }
                await pollFDAStatusAsync()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !staticPreview else { return }
            Task { @MainActor in
                await refreshEnvironmentAsync()
                await pollFDAStatusAsync()
            }
        }
    }

    private var stepProgressBar: some View {
        let step1Title = L("onboarding.step1.short", "Engine")
        let step2Title = L("onboarding.step2.short", "Service")
        let step3Title = L("onboarding.step3.short", "Permissions")
        return MountBridgeTabBar(
            items: [
                MountBridgeTabItem(
                    tab: 0,
                    title: step1Title,
                    symbol: "1.circle.fill",
                    badgeComplete: engineReady,
                    shortcutDigit: "1",
                    accessibilityLabel: L("onboarding.step_counter", "Step %d of 3", 1) + ": " + step1Title
                ),
                MountBridgeTabItem(
                    tab: 1,
                    title: step2Title,
                    symbol: "2.circle.fill",
                    badgeComplete: serviceReady,
                    shortcutDigit: "2",
                    accessibilityLabel: L("onboarding.step_counter", "Step %d of 3", 2) + ": " + step2Title
                ),
                MountBridgeTabItem(
                    tab: 2,
                    title: step3Title,
                    symbol: "3.circle.fill",
                    badgeComplete: hasConfirmedWriter,
                    shortcutDigit: "3",
                    accessibilityLabel: L("onboarding.step_counter", "Step %d of 3", 3) + ": " + step3Title
                ),
            ],
            selection: Binding(get: { step }, set: { next in
                if !installingService && (next != 2 || serviceReady) { step = next }
            })
        )
    }

    // MARK: - Step 1: NTFS Engine

    private var stepOneEngineView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("onboarding.step1.title", "NTFS Engine"))
                    .font(.title3.bold())
                Text(L("onboarding.step1.subtitle", "MountBridge works without kernel extensions or lowering macOS security settings."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if fskitActive {
                statusCard(
                    icon: "checkmark.seal.fill",
                    tint: .teal,
                    title: L("onboarding.step1.fskit_ready", "MountBridge FSKit Extension Ready"),
                    body: L("onboarding.step1.fuset_desc", "Ready to mount Windows NTFS drives safely without kernel extensions.")
                ) {
                    HStack(spacing: 8) {
                        Button(L("ui.button.open_fskit_settings", "Open File System Extensions")) {
                            openFSKitSystemSettings()
                        }
                        .controlSize(.small)
                        Button(L("onboarding.step1.recheck", "Check Again")) {
                            refreshEnvironment()
                        }
                        .controlSize(.small)
                    }
                }
            } else if env.backendKind != NTFSBackendKind.localNFS && env.fskitImmediatelyReady {
                statusCard(
                    icon: "puzzlepiece.extension.fill",
                    tint: .blue,
                    title: L("settings.ntfs.backend_fskit", "MountBridge FSKit Extension"),
                    body: L("onboarding.step1.fskit_desc", "The MountBridge FSKit file system extension is built into the app. Enable it in System Settings → General → Login Items & Extensions → File System Extensions.")
                ) {
                    HStack(spacing: 8) {
                        Button(L("ui.button.open_fskit_settings", "Open File System Extensions")) {
                            openFSKitSystemSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                        .controlSize(.small)
                        Button(L("onboarding.step1.recheck", "Check Again")) {
                            refreshEnvironment()
                        }
                        .controlSize(.small)
                    }
                }
            } else {
                if env.localBridgeReady {
                    statusCard(
                        icon: "checkmark.seal.fill",
                        tint: .teal,
                        title: env.backendKind == NTFSBackendKind.localNFS
                            ? backendDisplayName(env.backendKind) : L("onboarding.step1.fuset_ready", "FUSE-T Detected"),
                        body: L("onboarding.step1.fuset_desc", "Ready to mount Windows NTFS drives safely over the built-in macOS local bridge.")
                    ) {
                        Button(L("onboarding.step1.recheck", "Check Again")) {
                            refreshEnvironment()
                        }
                        .controlSize(.small)
                    }
                } else if !env.hasLocalDriverBinary {
                    statusCard(
                        icon: "info.circle.fill",
                        tint: .teal,
                        title: L("onboarding.step1.oss_clean_title", "NTFS Support"),
                        body: L(
                            "onboarding.step1.oss_clean_desc",
                            "Install the NTFS service from the current version of MountBridge to enable writing."
                        )
                    ) {
                        Button(L("onboarding.step1.recheck", "Check Again")) {
                            refreshEnvironment()
                        }
                        .controlSize(.small)
                    }
                } else {
                    statusCard(
                        icon: "arrow.down.circle.fill",
                        tint: .orange,
                        title: L("onboarding.step1.install_needed", "Install FUSE-T to Enable NTFS Write"),
                        body: L("onboarding.step1.install_desc", "Install FUSE-T with Homebrew in Terminal, or download the official installer package from GitHub.")
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Text(brewCommand)
                                    .font(.system(size: 12, design: .monospaced))
                                    .environment(\.layoutDirection, .leftToRight)
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1)))

                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(brewCommand, forType: .string)
                                    copiedCommand = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                        copiedCommand = false
                                    }
                                } label: {
                                    Label(
                                        copiedCommand
                                            ? L("ui.button.copied", "Copied")
                                            : L("onboarding.step1.copy_cmd", "Copy Command"),
                                        systemImage: copiedCommand ? "checkmark" : "doc.on.doc"
                                    )
                                }
                                .controlSize(.small)
                            }

                            HStack(spacing: 8) {
                                Button {
                                    NSWorkspace.shared.open(fuseTReleasesURL)
                                } label: {
                                    Label(L("onboarding.step1.download_fuset", "Download FUSE-T Releases…"), systemImage: "arrow.up.right.square")
                                }
                                .controlSize(.small)

                                Button {
                                    refreshEnvironment()
                                } label: {
                                    Label(L("onboarding.step1.recheck", "Re-check"), systemImage: "arrow.clockwise")
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }

            DisclosureGroup(L("ui.disclosure.technical_details", "Technical Details")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("settings.ntfs.backend_label", "Detected Engine: %@", backendDisplayName(env.backendKind)))
                        .font(.caption)
                    if let path = env.fuseTPath {
                        Text(L("onboarding.step1.fuset_server_path", "FUSE-T server: %@", path))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 6)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Step 2: Background Service

    private var stepTwoServiceView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("onboarding.step2.title", "Background Service"))
                    .font(.title3.bold())
                Text(L("onboarding.step2.subtitle", "The privileged background helper safely handles NTFS mounting, journal recovery, and disk formatting without repeated password prompts."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !env.isDeveloperIDSigned && !env.runningFromApplications {
                statusCard(
                    icon: "folder.badge.questionmark",
                    tint: .orange,
                    title: L("onboarding.step2.move_apps_title", "Move MountBridge to Applications"),
                    body: L("onboarding.step2.move_apps_desc", "Move MountBridge to the Applications folder and reopen it so the background service can connect securely.")
                ) {
                    EmptyView()
                }
            }

            let updateNeeded = model.ntfsOutdated || (model.ntfsConfigured && model.ntfsUpdateAvailable)
            let statusTint: Color = updateNeeded ? .orange : serviceReady ? .teal : (env.helperServiceStatus == .requiresApproval ? .orange : .secondary)
            let statusIcon: String = updateNeeded ? "arrow.triangle.2.circlepath" : serviceReady ? "checkmark.shield.fill" : (env.helperServiceStatus == .requiresApproval ? "exclamationmark.triangle.fill" : "gearshape.2")
            let statusTitle: String = updateNeeded ? L("onboarding.step2.update_btn", "Update NTFS Service…") : serviceReady
                ? L("onboarding.step2.status_active", "Background Service Active")
                : env.helperServiceStatus == .requiresApproval
                    ? L("onboarding.step2.status_approval", "Approval Needed in System Settings")
                    : L("onboarding.step2.status_not_installed", "Service Not Installed Yet")

            statusCard(
                icon: statusIcon,
                tint: statusTint,
                title: statusTitle,
                body: model.ntfsStatus.isEmpty ? HelperServiceManager.statusDescription(env.helperServiceStatus) : model.ntfsStatus
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        // Show ONE canonical service activation button to prevent spawning two competing daemons.
                        if env.usesSMAppServiceRegistration {
                            if env.helperServiceStatus != .enabled && !model.ntfsConfigured {
                                Button(L("onboarding.step2.register_btn", "Register Background Service")) {
                                    registerHelperService()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.teal)
                                .controlSize(.small)
                            }
                            if env.helperServiceStatus == .requiresApproval || (env.helperServiceStatus == .enabled && !model.ntfsConfigured) {
                                Button(L("onboarding.step2.open_login_items", "Open Login Items & Extensions")) {
                                    HelperServiceManager.openSystemSettings()
                                }
                                .controlSize(.small)
                            }
                        } else if !model.ntfsConfigured || model.ntfsUpdateAvailable {
                            let blockedByAppLocation = !env.isDeveloperIDSigned && !env.runningFromApplications
                            Button(updateNeeded
                                   ? L("onboarding.step2.update_btn", "Update NTFS Service…")
                                   : L("onboarding.step2.install_btn", "Install NTFS Service…")) {
                                runLegacyServiceInstall()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.teal)
                            .controlSize(.small)
                            .disabled(model.busy || installingService || blockedByAppLocation)
                        }

                        Button(L("onboarding.step1.recheck", "Re-check")) {
                            installFeedbackError = nil
                            refreshEnvironment()
                            pollFDAStatus()
                        }
                        .controlSize(.small)
                        .disabled(installingService)
                    }

                    if installingService {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L("ui.msg.ntfs_setting_up", "Setting up NTFS service. macOS may prompt for your administrator password…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if let feedbackError = installFeedbackError ?? registrationError {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(feedbackError)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Step 3: Full Disk Access

    private var stepThreeFDAView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("onboarding.step3.title", "Full Disk Access"))
                    .font(.title3.bold())
                Text(L("onboarding.step3.subtitle", "macOS requires Full Disk Access for the NTFS helper so it can safely verify and mount raw external partitions."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if serviceReady {
                Toggle(L("ui.settings.automount", "Automatically mount new external drives"), isOn: $model.auto)
                    .onChange(of: model.auto) { _, enabled in
                        if enabled {
                            model.mountQueue = AutoMountQueue()
                            model.retryDeniedVolumes()
                            model.schedule()
                        }
                    }
                    .help(L("settings.general.automount_hint", "Automatically mounts external drives and enables NTFS read & write when connected."))
                Text(L("settings.general.automount_hint", "Automatically mounts external drives and enables NTFS read & write when connected."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Live status indicator (avoids infinite spinner on clean GPL builds without a write driver)
            let fdaTint: Color = fdaReady ? .teal : (model.ntfsPermissionRequired ? .orange : (serviceReady ? .teal : .secondary))
            HStack(spacing: 10) {
                if fdaReady {
                    Image(systemName: hasConfirmedWriter ? "checkmark.circle.fill" : "info.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.teal)
                    Text(L("onboarding.step3.live_granted", "NTFS driver ready. Access is checked for each volume."))
                        .font(.headline)
                        .foregroundStyle(.primary)
                } else if model.ntfsPermissionRequired {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 16))
                        .foregroundStyle(.orange)
                    Text(L("onboarding.step3.live_waiting", "Waiting for Full Disk Access… Checking automatically every 2 seconds"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if serviceReady {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 16))
                        .foregroundStyle(.teal)
                    Text(L("onboarding.step3.live_service_ready", "Background service is active. Grant Full Disk Access below so macOS allows direct external disk access."))
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                    Text(L("onboarding.step3.live_not_running", "Start or install the Background Service in Step 2 to verify Full Disk Access."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                fdaTint.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: fdaTint == .secondary ? nil : fdaTint))
            .accessibilityElement(children: .combine)

            // Step-by-step Full Disk Access instructions (uses '+' + Shift+Cmd+G to avoid
            // macOS Sequoia/Tahoe Privacy & Security drag-and-drop extension crashes).
            VStack(alignment: .leading, spacing: 10) {
                Text(L("onboarding.step3.inst1", "1. Click “Copy Path” (or “Reveal Service”) to get MountBridge NTFS.app."))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("onboarding.step3.inst2", "2. Click “Open Privacy Settings” to open Full Disk Access, then click “+” at the bottom of the list."))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("onboarding.step3.inst3", "3. Press Shift+Cmd+G, paste the path, select MountBridge NTFS.app, and enable its switch."))
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        fdaCopyPathButton.fixedSize()
                        fdaRevealServiceButton.fixedSize()
                        fdaOpenPrivacyButton.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            fdaCopyPathButton.fixedSize()
                            fdaRevealServiceButton.fixedSize()
                        }
                        fdaOpenPrivacyButton.fixedSize()
                    }
                }
                .padding(.top, 4)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(MountBridgeCardBorder(cornerRadius: 12))

            // Both Developer ID and admin-authorized ad-hoc NTFS formatting execute inside MountBridge NTFS.app.
            if serviceReady {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .foregroundStyle(.teal)
                        .font(.system(size: 14))
                        .padding(.top, 1)
                    Text(L("onboarding.step3.no_second_fda", "Once MountBridge NTFS has Full Disk Access, MountBridge.app does not need a separate Full Disk Access entry for NTFS formatting."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.teal.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(MountBridgeCardBorder(cornerRadius: 10, tint: .teal))
            }
        }
    }

    private var fdaCopyPathButton: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(resolvedServiceAppURL().path, forType: .string)
            copiedServicePath = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                copiedServicePath = false
            }
        } label: {
            Label(
                copiedServicePath
                    ? L("ui.button.copied", "Copied")
                    : L("ui.button.copy_path", "Copy Path"),
                systemImage: copiedServicePath ? "checkmark" : "doc.on.doc"
            )
        }
        .controlSize(.small)
    }

    private var fdaRevealServiceButton: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([resolvedServiceAppURL()])
        } label: {
            Label(L("ui.button.reveal_service", "Reveal Service"), systemImage: "folder")
        }
        .controlSize(.small)
    }

    private var fdaOpenPrivacyButton: some View {
        Button {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        } label: {
            Label(L("ui.button.open_privacy", "Open Privacy Settings"), systemImage: "lock.shield")
        }
        .buttonStyle(.borderedProminent)
        .tint(.teal)
        .controlSize(.small)
    }

    private func openFSKitSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            if !NSWorkspace.shared.open(url) {
                HelperServiceManager.openSystemSettings()
            }
        } else {
            HelperServiceManager.openSystemSettings()
        }
    }

    @ViewBuilder
    private func statusCard<Actions: View>(
        icon: String,
        tint: Color,
        title: String,
        body: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .foregroundStyle(tint == .secondary ? .secondary : tint)
                    .accessibilityHidden(true)
                Text(title)
                    .foregroundStyle(.primary)
            }
            .font(.headline)
            Text(body)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            actions()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((tint == .secondary ? Color.primary : tint).opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(MountBridgeCardBorder(cornerRadius: 12, tint: tint == .secondary ? nil : tint))
    }

    private func backendDisplayName(_ kind: String) -> String {
        switch kind {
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

    @MainActor
    private func refreshEnvironment() {
        Task { @MainActor in await refreshEnvironmentAsync() }
    }

    @MainActor
    private func refreshEnvironmentAsync() async {
        let snapshot = await withCheckedContinuation { (continuation: CheckedContinuation<OnboardingEnvironmentSnapshot, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: OnboardingEnvironmentSnapshot.live())
            }
        }
        if env != snapshot {
            env = snapshot
        }
    }

    @MainActor
    private func runLegacyServiceInstall() {
        guard !installingService, !model.globalBusy else { return }
        installingService = true
        installFeedbackError = nil
        registrationError = nil
        model.setupNTFS(quietUI: true) { reply in
            installingService = false
            if reply.protocolVersion == ntfsProtocolVersion {
                step = 2
            } else if !reply.ok {
                installFeedbackError = reply.message
            }
            Task { @MainActor in
                await refreshEnvironmentAsync()
                await pollFDAStatusAsync()
            }
        }
    }

    @MainActor
    private func registerHelperService() {
        registrationError = nil
        installFeedbackError = nil
        do {
            try HelperServiceManager.register()
            Task { @MainActor in
                await refreshEnvironmentAsync()
                if env.helperServiceStatus == .requiresApproval {
                    HelperServiceManager.openSystemSettings()
                }
                await pollFDAStatusAsync()
            }
        } catch {
            registrationError = L("onboarding.step2.register_error", "Service registration: %@", error.localizedDescription)
            Task { @MainActor in await refreshEnvironmentAsync() }
        }
    }

    @MainActor
    private func pollFDAStatus() {
        Task { @MainActor in await pollFDAStatusAsync() }
    }

    @MainActor
    private func pollFDAStatusAsync() async {
        guard !pollingInFlight else { return }
        pollingInFlight = true
        defer { pollingInFlight = false }
        let (status, helperStatus) = await withCheckedContinuation { (continuation: CheckedContinuation<(Reply, HelperServiceStatus), Never>) in
            DispatchQueue.global(qos: .utility).async {
                let status = ntfsServiceStatus()
                let helperStatus = HelperServiceManager.status()
                continuation.resume(returning: (status, helperStatus))
            }
        }
        if env.helperServiceStatus != helperStatus {
            env.helperServiceStatus = helperStatus
        }
        if status.uncertain != true {
            model.applyServiceStatus(status)
            if let kind = status.backendKind, model.ntfsBackendKind != kind {
                model.ntfsBackendKind = kind
            }
            if status.ok && (status.backendKind ?? model.ntfsBackendKind) == NTFSBackendKind.fskit && !env.fskitEnabled {
                env.fskitEnabled = true
            }
        }
    }
}
