// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

struct AppBrandIconView: View {
    let size: CGFloat

    static func resolveBundledIcon(bundle: Bundle = .main) -> NSImage? {
        if let icnsURL = bundle.url(forResource: "MountBridge", withExtension: "icns"),
           let image = NSImage(contentsOf: icnsURL),
           image.isValid {
            return image
        }
        if bundle.bundleURL.pathExtension == "app",
           bundle.object(forInfoDictionaryKey: "CFBundleIconFile") != nil,
           let appIcon = NSApp?.applicationIconImage,
           appIcon.isValid {
            return appIcon
        }
        return nil
    }

    var body: some View {
        Group {
            if let icon = Self.resolveBundledIcon() {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                fallbackGeometricBadge
            }
        }
        .accessibilityHidden(true)
    }

    /// 100% original SwiftUI geometric SSD enclosure badge with zero SF Symbols.
    private var fallbackGeometricBadge: some View {
        let corner = size * 0.225
        let slabWidth = size * 0.68
        let slabHeight = size * 0.50
        let slabCorner = size * 0.105
        let ledSize = max(3.5, size * 0.095)

        return ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.06, green: 0.56, blue: 0.62),
                            Color(red: 0.05, green: 0.30, blue: 0.42),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.38), Color.white.opacity(0.06)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: max(0.75, size * 0.022)
                        )
                )

            // Minimalist silver/white SSD enclosure slab
            ZStack {
                RoundedRectangle(cornerRadius: slabCorner, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white, Color(white: 0.88)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .shadow(color: Color.black.opacity(0.22), radius: size * 0.06, x: 0, y: size * 0.03)
                    .overlay(
                        RoundedRectangle(cornerRadius: slabCorner, style: .continuous)
                            .stroke(Color.white.opacity(0.85), lineWidth: max(0.5, size * 0.015))
                    )

                // Geometric eject chevron + bar drawn with pure SwiftUI Path
                Path { path in
                    let w = slabWidth
                    let h = slabHeight
                    let cx = w * 0.48
                    let topY = h * 0.20
                    let baseY = h * 0.53
                    let halfBase = w * 0.175
                    path.move(to: CGPoint(x: cx, y: topY))
                    path.addLine(to: CGPoint(x: cx + halfBase, y: baseY))
                    path.addLine(to: CGPoint(x: cx - halfBase, y: baseY))
                    path.closeSubpath()

                    let barY = h * 0.63
                    let barH = max(2.0, h * 0.13)
                    let barRect = CGRect(
                        x: cx - halfBase,
                        y: barY,
                        width: halfBase * 2.0,
                        height: barH
                    )
                    path.addRoundedRect(in: barRect, cornerSize: CGSize(width: barH * 0.45, height: barH * 0.45))
                }
                .fill(Color(red: 0.05, green: 0.36, blue: 0.45))

                // Subtle enclosure bevel line & glowing teal status indicator dot
                VStack {
                    Spacer(minLength: 0)
                    HStack(spacing: size * 0.04) {
                        Capsule()
                            .fill(Color(red: 0.08, green: 0.24, blue: 0.32).opacity(0.22))
                            .frame(width: slabWidth * 0.22, height: max(1.5, size * 0.032))
                        Spacer(minLength: 0)
                        ZStack {
                            Circle()
                                .fill(Color(red: 0.10, green: 0.85, blue: 0.80).opacity(0.42))
                                .frame(width: ledSize * 1.75, height: ledSize * 1.75)
                            Circle()
                                .fill(Color(red: 0.08, green: 0.78, blue: 0.72))
                                .frame(width: ledSize, height: ledSize)
                        }
                    }
                    .padding(.horizontal, slabWidth * 0.11)
                    .padding(.bottom, slabHeight * 0.10)
                }
            }
            .frame(width: slabWidth, height: slabHeight)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Shared Apple-HIG Secondary Window Components

struct MountBridgeCardBorder: View {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 12
    var tint: Color? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if let tint {
            shape.stroke(
                LinearGradient(
                    colors: [
                        tint.opacity(colorScheme == .dark ? 0.34 : 0.28),
                        tint.opacity(colorScheme == .dark ? 0.16 : 0.16),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
        } else {
            shape.stroke(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.12), Color.white.opacity(0.045)]
                        : [Color.black.opacity(0.09), Color.black.opacity(0.05)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
        }
    }
}

struct MountBridgeTabItem<Tab: Hashable>: Identifiable {
    let tab: Tab
    let title: String
    let symbol: String
    var badgeComplete: Bool = false
    var shortcutDigit: Character? = nil
    var accessibilityLabel: String? = nil

    var id: Tab { tab }
}

struct MountBridgeTabBar<Tab: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    let items: [MountBridgeTabItem<Tab>]
    @Binding var selection: Tab

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                MountBridgeTabButton(
                    item: item,
                    isSelected: selection == item.tab
                ) {
                    selection = item.tab
                }
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color.white.opacity(0.11), Color.white.opacity(0.05)]
                            : [Color.black.opacity(0.09), Color.black.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .animation(.easeOut(duration: 0.16), value: selection)
    }
}

private struct MountBridgeTabButton<Tab: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    let item: MountBridgeTabItem<Tab>
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    private var pillShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
    }

    private var pillBackground: some View {
        ZStack {
            if isSelected {
                if colorScheme == .light {
                    pillShape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.92))
                }
                pillShape.fill(Color.teal.opacity(colorScheme == .dark ? 0.16 : 0.12))
            } else if isHovered {
                pillShape.fill(Color.primary.opacity(0.045))
            }
        }
    }

    private var pillOverlay: some View {
        pillShape.stroke(
            LinearGradient(
                colors: isSelected
                    ? [
                        Color.teal.opacity(colorScheme == .dark ? 0.50 : 0.44),
                        Color.teal.opacity(colorScheme == .dark ? 0.26 : 0.24),
                    ]
                    : [Color.clear, Color.clear],
                startPoint: .top,
                endPoint: .bottom
            ),
            lineWidth: 1
        )
    }

    private var buttonLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: item.badgeComplete ? "checkmark.circle.fill" : item.symbol)
                .font(.system(size: 12, weight: (isSelected || item.badgeComplete) ? .semibold : .medium))
                .foregroundStyle(item.badgeComplete ? Color.teal : (isSelected ? Color.primary : Color.secondary))
                .accessibilityHidden(true)
            Text(item.title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .background(pillBackground)
        .overlay(pillOverlay)
        .contentShape(pillShape)
    }

    var body: some View {
        let baseButton = Button(action: action) {
            buttonLabel
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.accessibilityLabel ?? item.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            isHovered = hovering
        }

        if let digit = item.shortcutDigit {
            baseButton.keyboardShortcut(KeyEquivalent(digit), modifiers: .command)
        } else {
            baseButton
        }
    }
}

enum HelpTab: String, CaseIterable, Identifiable {
    case guide
    case shortcuts
    case support

    var id: String { rawValue }

    var title: String {
        switch self {
        case .guide:
            return L("help.tab.guide", "Quick Guide")
        case .shortcuts:
            return L("help.tab.shortcuts", "Shortcuts")
        case .support:
            return L("help.tab.support", "Troubleshooting")
        }
    }

    var symbol: String {
        switch self {
        case .guide:
            return "book.closed"
        case .shortcuts:
            return "command"
        case .support:
            return "wrench.and.screwdriver"
        }
    }
}

struct HelpView: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: HelpTab
    @State private var copiedDiagnostics = false
    var onOpenOnboarding: (() -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil
    var showCloseButton: Bool = true

    init(
        model: Model,
        initialTab: HelpTab = .guide,
        onOpenOnboarding: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        showCloseButton: Bool = true
    ) {
        self.model = model
        _selectedTab = State(initialValue: initialTab)
        self.onOpenOnboarding = onOpenOnboarding
        self.onOpenSettings = onOpenSettings
        self.showCloseButton = showCloseButton
    }

    var body: some View {
        let _ = model.languageVersion
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.teal)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("help.title", "MountBridge Help"))
                            .font(.title2.bold())
                        Text(L("help.subtitle", "Safe external drives, NTFS data protection, and keyboard shortcuts"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                MountBridgeTabBar(
                    items: [
                        MountBridgeTabItem(
                            tab: HelpTab.guide,
                            title: HelpTab.guide.title,
                            symbol: HelpTab.guide.symbol,
                            shortcutDigit: "1"
                        ),
                        MountBridgeTabItem(
                            tab: HelpTab.shortcuts,
                            title: HelpTab.shortcuts.title,
                            symbol: HelpTab.shortcuts.symbol,
                            shortcutDigit: "2"
                        ),
                        MountBridgeTabItem(
                            tab: HelpTab.support,
                            title: HelpTab.support.title,
                            symbol: HelpTab.support.symbol,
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
                VStack(alignment: .leading, spacing: 11) {
                    switch selectedTab {
                    case .guide:
                        guideTab
                    case .shortcuts:
                        shortcutsTab
                    case .support:
                        supportTab
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }

            if showCloseButton {
                Divider()
                HStack {
                    Text("MountBridge \(AppIdentity.displayVersion)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button(L("ui.button.close", "Close")) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
            }
        }
        .frame(minWidth: 560, idealWidth: 640, maxWidth: 740, minHeight: 460, idealHeight: 660, maxHeight: 760)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
    }

    private func helpCard(symbol: String, tint: Color, title: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(body)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(13)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(MountBridgeCardBorder(cornerRadius: 12))
    }

    @ViewBuilder
    private var guideTab: some View {
        helpCard(
            symbol: "eject.circle.fill",
            tint: .teal,
            title: L("help.guide.eject.title", "Safe Ejection"),
            body: L(
                "help.guide.eject.body",
                "Eject Drive unmounts every partition on the physical disk, finishes pending NTFS writes, lists apps and processes using the drive, and lets you gently quit them or explicitly confirm Force Stop & Eject. MountBridge never force-unmounts drives and always flushes disk buffers cleanly."
            )
        )
        helpCard(
            symbol: "shield.lefthalf.filled.badge.checkmark",
            tint: .teal,
            title: L("help.guide.ntfs.title", "NTFS Safety & Windows Journal Protection"),
            body: L(
                "help.guide.ntfs.body",
                "Before enabling writes, MountBridge checks the volume without modifying data. If Windows did not finish writing, MountBridge tests recovery first and keeps a rollback backup before applying changes. Volumes with Windows Hibernation, Fast Startup, or pending Windows checks stay safely Read-Only."
            )
        )
        helpCard(
            symbol: "moon.zzz.fill",
            tint: .blue,
            title: L("help.guide.sleep.title", "Sleep Auto-Eject & Windows/TV Cleanup"),
            body: L(
                "help.guide.sleep.body",
                "In Settings → Ejection & Sleep, you can enable automatic ejection when your Mac sleeps (with remount on wake) and opt-in removal of macOS .DS_Store / ._* metadata files right before ejecting, keeping drives clean for Windows PCs and TVs."
            )
        )
        helpCard(
            symbol: "lifepreserver.fill",
            tint: .orange,
            title: L("help.guide.rescue.title", "Verify, Repair & Cross-Disk File Rescue"),
            body: L(
                "help.guide.rescue.body",
                "Choose Drive Diagnostics for NTFS. Check & Repair is available for APFS, HFS+, exFAT and FAT. Save Readable Files copies accessible data to your Mac or another physical drive."
            )
        )
    }

    private func quickActionRow(symbol: String, tint: Color, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18, alignment: .center)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private var quickActionsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "hand.tap.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.teal)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("help.shortcuts.title", "Keyboard Shortcuts & Quick Actions"))
                        .font(.headline)
                    Text(L("help.shortcuts.subtitle", "Navigate drives, open in Finder or Terminal, and safely eject from anywhere in macOS."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                quickActionRow(
                    symbol: "arrow.down.circle.fill",
                    tint: .teal,
                    text: L("help.shortcuts.drop", "Drag and drop any external drive or folder onto the menu bar icon, Dock icon, or main window to eject it safely.")
                )
                quickActionRow(
                    symbol: "cursorarrow.click.2",
                    tint: .teal,
                    text: L("help.shortcuts.menubar", "Menu bar icon: Left-click for popover · Right-click for quick menu · ⌥-click to open MountBridge")
                )
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "bolt.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.teal)
                        .frame(width: 18, alignment: .center)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(L("settings.global_hotkey", "Global shortcut for Eject All"))
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            keycap(model.globalEjectHotKey.displayName)
                        }
                        Text(L("settings.global_hotkey_hint", "Safely ejects all non-pinned external drives from any app without Accessibility permission."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(MountBridgeCardBorder(cornerRadius: 12))
    }

    private func keycap(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .environment(\.layoutDirection, .leftToRight)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(MountBridgeCardBorder(cornerRadius: 6))
            .fixedSize()
    }

    private func shortcutRow(_ keys: [String], _ title: String, _ detail: String? = nil) -> some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 4) {
                ForEach(keys, id: \.self) { key in
                    keycap(key)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
            .frame(minWidth: 114, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func shortcutSectionCard<Content: View>(
        symbol: String,
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.teal)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.headline)
                Spacer(minLength: 0)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                content()
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(MountBridgeCardBorder(cornerRadius: 12))
    }

    @ViewBuilder
    private var shortcutsTab: some View {
        quickActionsCard

        shortcutSectionCard(
            symbol: "externaldrive.fill",
            title: L("menu.drives", "Drives")
        ) {
            shortcutRow(["↑ / ↓", "⌘1–⌘9"], L("help.shortcuts.nav_short", "Select previous or next drive"))
            Divider()
            shortcutRow(["⌘O / ↩"], L("menu.open_selected", "Open Selected Drive"))
            Divider()
            shortcutRow(["⌘T"], L("menu.open_terminal_selected", "Open in Terminal"))
            Divider()
            shortcutRow(["⌥⌘C"], L("menu.copy_path_selected", "Copy Mount Path"))
            Divider()
            let maintenance = model.maintenancePresentation(model.selectedVolume)
            shortcutRow(["⌘I"], maintenance.button, maintenance.help)
            Divider()
            shortcutRow(["⌘E"], L("menu.eject_selected", "Eject Selected Drive"))
            Divider()
            shortcutRow(["⌘⇧E"], L("help.key.eject_all.title", "Eject All Drives"), L("help.key.eject_all.desc", "Safely eject all idle external drives"))
            Divider()
            shortcutRow(["⌘R"], L("help.key.refresh.title", "Refresh Drives"), L("help.key.refresh.desc", "Rescan connected external drives and update status"))
        }

        shortcutSectionCard(
            symbol: "macwindow",
            title: "\(L("ui.menu.window", "Window")) · MountBridge"
        ) {
            shortcutRow(["⌘0"], L("ui.menu.open_app", "Open MountBridge"), L("help.key.open.desc", "Bring the main MountBridge window to the front"))
            Divider()
            shortcutRow(["⌘,"], L("help.key.settings.title", "Open Settings"), L("help.key.settings.desc", "Language, sleep auto-eject, write cache mode, and protected apps"))
            Divider()
            shortcutRow(["⌘L"], L("help.key.logs.title", "Logs & Diagnostics"), L("help.key.logs.desc", "View event history and export sanitized diagnostics"))
            Divider()
            shortcutRow(["⇧⌘S"], L("ui.menu.export_diagnostics", "Export Diagnostics Report…"), L("ui.msg.diagnostics_panel_title", "Save MountBridge Diagnostics Report"))
            Divider()
            shortcutRow(["⌘?"], L("help.key.help.title", "MountBridge Help"), L("help.key.help.desc", "Open this guide and keyboard shortcut reference"))
            Divider()
            shortcutRow(["⌘H", "⌘W"], L("help.key.window.title", "Hide / Close Window"), L("help.key.window.desc", "Keep MountBridge running quietly in the menu bar"))
            Divider()
            shortcutRow(["⌘Q"], L("help.key.quit.title", "Quit MountBridge"), L("help.key.quit.desc", "Finishes active checks before exiting (unavailable during formatting or repair)"))
        }
    }

    @ViewBuilder
    private var supportTab: some View {
        helpCard(
            symbol: "lock.shield",
            tint: .orange,
            title: L("help.faq.ro.title", "Why is my NTFS drive Read-Only?"),
            body: L(
                "help.faq.ro.body",
                "Common reasons:\n• Windows Hibernation or Fast Startup is active — shut down Windows completely.\n• The drive is flagged for chkdsk — check it on Windows first.\n• The NTFS backend or Full Disk Access is not yet enabled — open the NTFS Setup Wizard."
            )
        )
        helpCard(
            symbol: "hand.raised.fill",
            tint: .teal,
            title: L("help.faq.busy.title", "Why does macOS say my drive is busy?"),
            body: L(
                "help.faq.busy.body",
                "Another app, Terminal, Quick Look, or Spotlight is still using a file on the drive. MountBridge lists the active processes right on the ejection card so you can click Quit & Eject or confirm Force Stop & Eject, and you can enable automatic gentle closing in Settings → Ejection & Sleep."
            )
        )
        VStack(alignment: .leading, spacing: 10) {
            Text(L("help.support.actions", "Diagnostics & Setup"))
                .font(.headline)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    supportCopyDiagnosticsButton.fixedSize(horizontal: true, vertical: false)
                    supportSetupWizardButton.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    supportCopyDiagnosticsButton
                    supportSetupWizardButton
                }
            }
            .controlSize(.small)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    supportSettingsButton.fixedSize(horizontal: true, vertical: false)
                    supportDiskUtilityButton.fixedSize(horizontal: true, vertical: false)
                    supportPrivacyButton.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        supportSettingsButton.fixedSize(horizontal: true, vertical: false)
                        supportDiskUtilityButton.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                    }
                    supportPrivacyButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    supportSettingsButton
                    supportDiskUtilityButton
                    supportPrivacyButton
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(MountBridgeCardBorder(cornerRadius: 12))
    }

    private var supportCopyDiagnosticsButton: some View {
        Button {
            model.copyDiagnostics {
                copiedDiagnostics = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { copiedDiagnostics = false }
            }
        } label: {
            Label(
                copiedDiagnostics
                    ? L("ui.button.copied", "Copied")
                    : L("ui.button.copy_diagnostics", "Copy Diagnostics"),
                systemImage: copiedDiagnostics ? "checkmark" : "doc.on.doc"
            )
        }
    }

    private var supportSetupWizardButton: some View {
        Button {
            if let onOpenOnboarding {
                onOpenOnboarding()
            } else {
                dismiss()
                NotificationCenter.default.post(name: Notification.Name("MountBridgeShowOnboarding"), object: nil)
            }
        } label: {
            Label(L("ui.menu.setup_wizard", "NTFS Setup Wizard…"), systemImage: "wand.and.stars")
        }
    }

    private var supportSettingsButton: some View {
        Button {
            if let onOpenSettings {
                onOpenSettings()
            } else {
                dismiss()
                NotificationCenter.default.post(name: Notification.Name("MountBridgeShowSettings"), object: nil)
            }
        } label: {
            Label(L("ui.menu.settings", "Settings…"), systemImage: "gearshape")
        }
    }

    private var supportDiskUtilityButton: some View {
        Button {
            model.utility()
        } label: {
            Label(L("ui.button.disk_utility", "Disk Utility"), systemImage: "internaldrive")
        }
    }

    private var supportPrivacyButton: some View {
        Button {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        } label: {
            Label(L("ui.button.open_privacy", "Open Privacy Settings"), systemImage: "hand.raised")
        }
    }
}

struct AboutView: View {
    @ObservedObject var model: Model
    @State private var showLicenseText = false
    @State private var copiedInfo = false
    @State private var copiedDiagnostics = false

    private var architectureLabel: String {
        #if arch(arm64)
        let isUniversal = (Bundle.main.executableArchitectures?.count ?? 0) >= 2
        return isUniversal
            ? L("about.arch.apple_silicon_universal", "Apple Silicon (Universal)")
            : L("about.arch.apple_silicon", "Apple Silicon")
        #elseif arch(x86_64)
        return L("about.arch.intel", "Intel")
        #else
        return "macOS"
        #endif
    }

    private var diagnosticArchitectureLabel: String {
        #if arch(arm64)
        let isUniversal = (Bundle.main.executableArchitectures?.count ?? 0) >= 2
        return isUniversal ? "Apple Silicon (arm64 · Universal 2)" : "Apple Silicon (arm64)"
        #elseif arch(x86_64)
        let isUniversal = (Bundle.main.executableArchitectures?.count ?? 0) >= 2
        return isUniversal ? "Intel (x86_64 · Universal 2)" : "Intel (x86_64)"
        #else
        return "macOS"
        #endif
    }

    private var bundledLicenseText: String {
        let candidates = [
            Bundle.main.url(forResource: "LICENSE", withExtension: nil),
            Bundle.main.resourceURL?.appendingPathComponent("Licenses/LICENSE")
        ].compactMap { $0 }
        for url in candidates {
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                return text
            }
        }
        return "GNU General Public License v3.0 or later (GPL-3.0-or-later).\nIncludes statically linked NTFS-3G (tuxera/ntfs-3g, GPL-2.0-or-later)."
    }

    private var licensesDirectoryURL: URL? {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Licenses"),
              FileManager.default.fileExists(atPath: dir.path) else {
            return nil
        }
        return dir
    }

    private func copySystemInfo() {
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let info = """
        MountBridge \(AppIdentity.displayVersion)
        Bundle ID: \(AppIdentity.bundleIdentifier)
        Architecture: \(diagnosticArchitectureLabel)
        macOS: \(osVer)
        Developer ID Signed: \(AppIdentity.isDeveloperIDSigned)
        FSKit Embedded: \(fskitExtensionEmbedded())
        License: GPL-3.0-or-later
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info, forType: .string)
        copiedInfo = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { copiedInfo = false }
    }

    private var aboutCopyInfoButton: some View {
        Button {
            copySystemInfo()
        } label: {
            Label(
                copiedInfo
                    ? L("ui.button.copied", "Copied")
                    : L("about.button.copy_info", "Copy System Info"),
                systemImage: copiedInfo ? "checkmark" : "doc.on.doc"
            )
        }
    }

    private var aboutCopyDiagnosticsButton: some View {
        Button {
            model.copyDiagnostics {
                copiedDiagnostics = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { copiedDiagnostics = false }
            }
        } label: {
            Label(
                copiedDiagnostics
                    ? L("ui.button.copied", "Copied")
                    : L("ui.button.copy_diagnostics", "Copy Diagnostics"),
                systemImage: copiedDiagnostics ? "checkmark" : "stethoscope"
            )
        }
    }

    var body: some View {
        let _ = model.languageVersion
        ScrollView {
            VStack(spacing: 16) {
                AppBrandIconView(size: 80)
                    .shadow(color: Color.black.opacity(0.24), radius: 12, x: 0, y: 5)
                    .shadow(color: Color.teal.opacity(0.14), radius: 4, x: 0, y: 1)

                VStack(spacing: 4) {
                    Text("MountBridge")
                        .font(.title.bold())
                    Text(L("about.version_line", "Version %@ · %@", AppIdentity.displayVersion, architectureLabel))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(L("ui.app.tagline", "Safe NTFS & External Drives for macOS"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(L("about.license.title", "Open-Source License & Acknowledgments"))
                        .font(.system(size: 12, weight: .semibold))
                    Text(
                        L(
                            "about.license.body",
                            "Copyright © 2026 MountBridge Contributors. Licensed under GNU General Public License v3.0 or later (GPL-3.0-or-later). Uses NTFS-3G (tuxera/ntfs-3g, GPL-2.0-or-later) compiled statically from source. No telemetry, no network connections, and no proprietary binaries."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    Text("GPL-3.0-or-later · LICENSE · THIRD_PARTY_NOTICES.md")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .environment(\.layoutDirection, .leftToRight)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("macOS & FSKit: Apple Inc. · NTFS & Windows: Microsoft Corp.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()
                        .padding(.vertical, 2)

                    DisclosureGroup(L("about.license.view", "View License Text"), isExpanded: $showLicenseText) {
                        ScrollView {
                            Text(bundledLicenseText)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(height: 150)
                        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(MountBridgeCardBorder(cornerRadius: 8))
                        .padding(.top, 4)
                    }
                    .font(.caption)

                    if let dir = licensesDirectoryURL {
                        HStack {
                            Spacer()
                            Button {
                                NSWorkspace.shared.open(dir)
                            } label: {
                                Label(L("about.button.open_licenses", "Open Licenses Folder"), systemImage: "folder")
                            }
                            .controlSize(.small)
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(MountBridgeCardBorder(cornerRadius: 12))

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        aboutCopyInfoButton.fixedSize(horizontal: true, vertical: false)
                        aboutCopyDiagnosticsButton.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(spacing: 8) {
                        aboutCopyInfoButton
                        aboutCopyDiagnosticsButton
                    }
                }
                .controlSize(.small)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 440, idealWidth: 480, minHeight: 400, idealHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
    }
}
