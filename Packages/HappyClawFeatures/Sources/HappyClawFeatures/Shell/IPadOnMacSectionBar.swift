import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// Root of the four sections when the iPad build runs on a Mac in a regular-width window
/// (see `HCiPadOnMacChromePolicy`). iPadOS draws the sidebar-adaptable TabView's floating top
/// tab bar regardless of `toolbarVisibility(_:for: .tabBar)`, so this shell replaces the TabView
/// instead: the chat sidebar's footer and a thin bottom bar on the other sections switch sections,
/// as do ⌘1–⌘4. Only the selected section is mounted: what `SceneSession` holds (selected
/// session, workspace, settings page) survives a switch, view-local state such as search text
/// does not.
struct IPadOnMacSectionShell<Content: View, Fallback: View>: View {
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

    private var selected: AppTab { HCiPadOnMacChromePolicy.section(for: scene.selectedTab) }

    var body: some View {
        if HCiPadOnMacChromePolicy.usesSectionShell(isActive: HCiPadOnMacChromePolicy.isActive, isRegularWidth: isRegularWidth) {
            // Only the selected section is mounted: a hidden section would keep keyboard focus
            // (Return could send in an invisible chat) and miss its onDisappear cleanup.
            content(selected)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if selected != .chat { IPadOnMacSectionBar(showsTitles: true) }
                }
        } else {
            fallback()
        }
    }
}

/// Section switcher of `IPadOnMacSectionShell`: icons in the chat sidebar footer, icons with
/// titles in the bottom bar of the other sections.
struct IPadOnMacSectionBar: View {
    @Environment(SceneSession.self) private var scene
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    var showsTitles = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(HCiPadOnMacChromePolicy.sectionTabs) { tab in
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
        let isSelected = HCiPadOnMacChromePolicy.section(for: scene.selectedTab) == tab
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
            .frame(maxWidth: .infinity, minHeight: 32)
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
        .accessibilityIdentifier("ipad-on-mac-section-\(tab.rawValue)")
    }
}
