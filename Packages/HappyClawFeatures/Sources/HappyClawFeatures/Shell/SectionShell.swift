import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension View {
    /// Uses iOS 26 / macOS 26 `.safeAreaBar(edge:spacing:)` so system scroll edge effects
    /// blend cleanly behind chrome bars, falling back to `.safeAreaInset` on older releases.
    @ViewBuilder
    func hcSafeAreaBar<BarContent: View>(
        edge: VerticalEdge,
        spacing: CGFloat? = 0,
        @ViewBuilder content: () -> BarContent
    ) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.safeAreaBar(edge: edge, spacing: spacing, content: content)
        } else {
            self.safeAreaInset(edge: edge, spacing: spacing, content: content)
        }
    }
}

/// Window-local history. Project the new section immediately, before SwiftUI delivers onChange.
struct HCSectionKeepAlivePolicy: Sendable, Equatable {
    let selected: AppTab
    let mountedTabs: Set<AppTab>

    init(selected: AppTab, previous: Self? = nil) {
        let section = HCShellChromePolicy.section(for: selected)
        self.selected = section
        mountedTabs = (previous?.mountedTabs ?? []).union([section])
    }

    func shouldResignFocus(from previous: Self?) -> Bool {
        guard let previous else { return false }
        return previous.selected != selected
    }

    func history(keepingAlive: Bool) -> Self? {
        keepingAlive ? self : nil
    }

    struct Presentation: Equatable, Sendable {
        let isSelected: Bool
        var opacity: Double { isSelected ? 1 : 0 }
        var allowsHitTesting: Bool { isSelected }
        var accessibilityHidden: Bool { !isSelected }
        var zIndex: Double { isSelected ? 1 : 0 }
    }

    func presentation(for tab: AppTab) -> Presentation {
        Presentation(isSelected: HCShellChromePolicy.section(for: tab) == selected)
    }
}

extension View {
    /// One responder handoff per window switch, even when both Mac columns have a stack.
    @MainActor
    func trackSectionHistory(_ next: HCSectionKeepAlivePolicy?, history: Binding<HCSectionKeepAlivePolicy?>) -> some View {
        onChange(of: next, initial: true) { _, current in
            if current?.shouldResignFocus(from: history.wrappedValue) == true {
                #if canImport(UIKit)
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                #elseif canImport(AppKit)
                NSApp?.keyWindow?.makeFirstResponder(nil)
                #endif
            }
            history.wrappedValue = current
        }
    }
}

extension EnvironmentValues {
    /// Whether the enclosing keep-alive section in `HCSectionStack` is currently visible.
    @Entry var hcIsSectionActive = true
    /// Whether the conversation sidebar is currently revealed (used to defer closed-sidebar list syncs).
    @Entry var hcIsSidebarVisible = true
    /// Whether the unfolded Duo landscape trailing thumb action rail currently owns New Chat / Search / Settings.
    @Entry var hcDuoTrailingActionRailShown = false
}

struct HCSectionStack<Content: View>: View {
    let policy: HCSectionKeepAlivePolicy
    @ViewBuilder let content: (AppTab) -> Content

    var body: some View {
        ZStack {
            ForEach(HCShellChromePolicy.sectionTabs.filter { policy.mountedTabs.contains($0) }) { tab in
                let presentation = policy.presentation(for: tab)
                content(tab)
                    .environment(\.hcIsSectionActive, presentation.isSelected)
                    .opacity(presentation.opacity)
                    .allowsHitTesting(presentation.allowsHitTesting)
                    // Hit testing alone leaves keyboard shortcuts enabled.
                    .disabled(!presentation.isSelected)
                    .accessibilityHidden(presentation.accessibilityHidden)
                    .zIndex(presentation.zIndex)
            }
        }
    }
}

/// Root of the four sections in a regular-width window (see `HCShellChromePolicy`). iPadOS draws
/// the sidebar-adaptable TabView's floating top tab bar regardless of
/// `toolbarVisibility(_:for: .tabBar)`, so this shell replaces the TabView instead: the chat
/// sidebar's footer and a thin bottom bar on the other sections switch sections, as do ⌘1–⌘4.
///
/// Regular windows retain visited sections. Compact windows discard that history and use TabView.
struct HCSectionShell<Content: View, Fallback: View>: View {
    @Environment(SceneSession.self) private var scene
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var history: HCSectionKeepAlivePolicy? = nil
    @ViewBuilder let content: (AppTab) -> Content
    @ViewBuilder let fallback: () -> Fallback

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    private var selected: AppTab { HCShellChromePolicy.section(for: scene.selectedTab) }

    private var usesSectionShell: Bool {
        HCShellChromePolicy.usesSectionShell(isRegularWidth: isRegularWidth)
    }

    var body: some View {
        let policy = HCSectionKeepAlivePolicy(selected: selected, previous: history).history(keepingAlive: usesSectionShell)
        shell(policy)
            .trackSectionHistory(policy, history: $history)
            .onChange(of: usesSectionShell) { _, nowRegular in
                // Switching between the TabView and the section shell rebuilds every section, so
                // their own size-class handlers never see the change; migrate Settings' navigation
                // (compact stack ⇄ split selection) here, where the shell stays mounted.
                let next = HCAdaptiveNavigationPolicy.transitionPlatformState(
                    toRegular: nowRegular,
                    compactPath: scene.platformPath,
                    splitSelection: scene.selectedPlatformDestination
                )
                scene.platformPath = next.compactPath
                scene.selectedPlatformDestination = next.splitSelection
            }
    }

    @ViewBuilder private func shell(_ policy: HCSectionKeepAlivePolicy?) -> some View {
        if let policy {
            HCSectionStack(policy: policy) { tab in
                content(tab)
                    .hcSafeAreaBar(edge: .bottom, spacing: 0) {
                        if tab != .chat { HCSectionBar(showsTitles: true) }
                    }
            }
        } else {
            fallback()
        }
    }
}

/// Section switcher of `HCSectionShell`: icons in the chat sidebar footer, icons with
/// titles in the bottom bar of the other sections.
struct HCSectionBar: View {
    @Environment(SceneSession.self) private var scene
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    var showsTitles = false
    var omitsPlatform = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(HCShellChromePolicy.sectionTabs(omitsPlatformForTrailingRail: omitsPlatform)) { tab in
                sectionButton(tab)
            }
        }
        .frame(maxWidth: showsTitles ? 520 : .infinity)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.border.opacity(0.6)).frame(height: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("分区")
    }

    private func sectionButton(_ tab: AppTab) -> some View {
        let isSelected = HCShellChromePolicy.section(for: scene.selectedTab) == tab
        let badge = tab == .platform ? store.pendingInboxBadgeCount : 0
        return Button {
            scene.selectedTab = tab
        } label: {
            Group {
                if showsTitles {
                    Label(tab.title, systemImage: tab.systemImage).labelStyle(.titleAndIcon)
                } else {
                    Image(systemName: tab.systemImage)
                }
            }
            .font(.subheadline.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
            // 44pt touch target on an iPad; the pointer-driven iPad-on-Mac bar stays compact.
            .frame(maxWidth: .infinity, minHeight: HCShellChromePolicy.sectionButtonMinHeight(isiPadOnMac: HCiPadOnMacChromePolicy.isActive))
            .overlay(alignment: .topTrailing) {
                if badge > 0 {
                    Circle().fill(palette.danger).frame(width: 7, height: 7).offset(x: showsTitles ? -8 : -14, y: 4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tab.title)
        .accessibilityLabel(badge > 0 ? "\(tab.title)，\(badge) 项待处理" : tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("section-bar-\(tab.rawValue)")
    }
}
