import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
#if canImport(UIKit)
import UIKit
#endif

extension HCShellChromePolicy {
    /// An iPad, or the iPad build running on a Mac (both report the pad idiom).
    @MainActor static var isPadIdiom: Bool {
        #if canImport(UIKit)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }
}

/// Root of the four sections in a regular-width window (see `HCShellChromePolicy`). iPadOS draws
/// the sidebar-adaptable TabView's floating top tab bar regardless of
/// `toolbarVisibility(_:for: .tabBar)`, so this shell replaces the TabView instead: the chat
/// sidebar's footer and a thin bottom bar on the other sections switch sections, as do ⌘1–⌘4.
///
/// Only the selected section is mounted. What `SceneSession` holds survives a switch (selected
/// session and workspace, settings page, 智能体 / 自动化 selections, the list's grouping); view-local
/// state such as search text and open dialogs does not.
struct HCSectionShell<Content: View, Fallback: View>: View {
    @Environment(SceneSession.self) private var scene
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @ViewBuilder let content: (AppTab) -> Content
    @ViewBuilder let fallback: () -> Fallback

    private var isRegularWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass != .compact
        #else
        true
        #endif
    }

    private var selected: AppTab { HCShellChromePolicy.section(for: scene.selectedTab) }

    private var usesSectionShell: Bool {
        HCShellChromePolicy.usesSectionShell(isRegularWidth: isRegularWidth, isPadIdiom: HCShellChromePolicy.isPadIdiom)
    }

    var body: some View {
        shell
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

    @ViewBuilder private var shell: some View {
        if usesSectionShell {
            // Only the selected section is mounted: a hidden section would keep keyboard focus
            // (Return could send in an invisible chat) and miss its onDisappear cleanup.
            content(selected)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if selected != .chat { HCSectionBar(showsTitles: true) }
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

    var body: some View {
        HStack(spacing: 4) {
            ForEach(HCShellChromePolicy.sectionTabs) { tab in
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
