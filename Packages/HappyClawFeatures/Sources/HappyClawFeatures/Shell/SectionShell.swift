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
