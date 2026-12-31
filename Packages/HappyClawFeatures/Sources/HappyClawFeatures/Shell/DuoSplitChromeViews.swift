import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Interactive split divider along the trailing edge of a regular-width / unfolded Duo sidebar.
/// Dragging resizes between 220–340pt; dragging below 180pt displays a clear `×` collapse indicator
/// and collapses the sidebar into `DuoCollapsedIconRail` on release.
struct DuoSplitDividerHandle: View {
    let currentWidth: CGFloat
    let onDragChanged: (HCDuoAdaptiveLayoutPolicy.SidebarDragEvaluation) -> Void
    let onCommitWidth: (CGFloat) -> Void
    let onCollapse: () -> Void

    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var dragStartWidth: CGFloat? = nil
    @State private var showsCollapseBadge = false

    private var isDragging: Bool { dragStartWidth != nil }

    var body: some View {
        ZStack {
            Color.clear
                .frame(width: 16)
                .contentShape(Rectangle())

            Rectangle()
                .fill(isDragging ? palette.accent.opacity(0.65) : palette.border.opacity(0.55))
                .frame(width: isDragging ? 2 : 0.5)

            Capsule(style: .continuous)
                .fill(isDragging ? palette.accent : palette.textMuted.opacity(0.45))
                .frame(width: isDragging ? 4 : 3, height: isDragging ? 40 : 28)

            if showsCollapseBadge {
                collapseBadge
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity))
            }
        }
        .frame(maxHeight: .infinity)
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(DuoSplitSpace.name))
                .onChanged { value in
                    let start = dragStartWidth ?? currentWidth
                    if dragStartWidth == nil {
                        dragStartWidth = start
                    }
                    let eval = HCDuoAdaptiveLayoutPolicy.evaluateSidebarDrag(
                        startWidth: start,
                        translationWidth: value.translation.width
                    )
                    if eval.showsCollapseIndicator != showsCollapseBadge {
                        HCHaptics.selection()
                        withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                            showsCollapseBadge = eval.showsCollapseIndicator
                        }
                    }
                    onDragChanged(eval)
                }
                .onEnded { value in
                    let start = dragStartWidth ?? currentWidth
                    let eval = HCDuoAdaptiveLayoutPolicy.evaluateSidebarDrag(
                        startWidth: start,
                        translationWidth: value.translation.width
                    )
                    dragStartWidth = nil
                    if showsCollapseBadge {
                        withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                            showsCollapseBadge = false
                        }
                    }
                    switch eval.commitOutcome {
                    case .collapse:
                        HCHaptics.medium()
                        onCollapse()
                    case let .resize(width):
                        HCHaptics.light()
                        onCommitWidth(width)
                    }
                }
        )
        .accessibilityElement()
        .accessibilityLabel("调整侧边栏宽度")
        .accessibilityValue("\(Int(currentWidth.rounded())) 点")
        .accessibilityHint("左右拖动调整宽度，向左拖至最窄处可收起侧边栏")
        .accessibilityIdentifier("duo-split-divider-handle")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                onCommitWidth(HCDuoAdaptiveLayoutPolicy.clampedDraggableSidebarWidth(currentWidth + 20))
            case .decrement:
                let next = currentWidth - 20
                if currentWidth <= HCDuoAdaptiveLayoutPolicy.draggableSidebarWidthRange.lowerBound
                    || next < HCDuoAdaptiveLayoutPolicy.sidebarCollapseThreshold {
                    onCollapse()
                } else {
                    onCommitWidth(HCDuoAdaptiveLayoutPolicy.clampedDraggableSidebarWidth(next))
                }
            @unknown default:
                break
            }
        }
    }

    @ViewBuilder
    private var collapseBadge: some View {
        let content = Image(systemName: "xmark")
            .hcFont(.caption, weight: .bold)
            .foregroundStyle(palette.danger)
            .frame(width: 30, height: 30)

        if reduceTransparency {
            content
                .background(Circle().fill(palette.groupedCard))
                .overlay(Circle().strokeBorder(palette.danger.opacity(0.6), lineWidth: 1))
                .accessibilityIdentifier("duo-split-collapse-indicator")
        } else {
            content
                .background(Circle().fill(.regularMaterial))
                .overlay(Circle().strokeBorder(palette.danger.opacity(0.55), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.14), radius: 6, y: 2)
                .accessibilityIdentifier("duo-split-collapse-indicator")
        }
    }
}

enum DuoSplitSpace {
    static let name = "hc-duo-split-container"
}

/// Narrow leading icon rail (`56pt`) displayed after the user drags the regular-width sidebar
/// divider below `180pt` to collapse the full conversation list.
struct DuoCollapsedIconRail: View {
    let showsTrailingActionRail: Bool
    let canCreateSession: Bool
    let onExpandSidebar: () -> Void
    let onNewChat: () -> Void
    let onOpenSearch: () -> Void

    @Environment(SceneSession.self) private var scene
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    private var omitsTrailingActions: Bool {
        HCDuoAdaptiveLayoutPolicy.omitsDuplicatedSidebarActions(showsTrailingActionRail: showsTrailingActionRail)
    }

    var body: some View {
        VStack(spacing: 8) {
            Button {
                HCHaptics.light()
                onExpandSidebar()
            } label: {
                Image(systemName: "sidebar.leading")
                    .hcFont(.body, weight: .medium)
                    .foregroundStyle(palette.textPrimary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开侧边栏")
            .accessibilityIdentifier("duo-collapsed-rail-expand")

            Divider()
                .padding(.horizontal, 10)

            ForEach(HCShellChromePolicy.sectionTabs(omitsPlatformForTrailingRail: omitsTrailingActions)) { tab in
                let isSelected = HCShellChromePolicy.section(for: scene.selectedTab) == tab
                let badge = tab == .platform ? store.pendingInboxBadgeCount : 0
                Button {
                    HCHaptics.selection()
                    scene.selectedTab = tab
                } label: {
                    Image(systemName: tab.systemImage)
                        .hcFont(.body, weight: isSelected ? .semibold : .regular)
                        .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                        .frame(width: 44, height: 44)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.accentSoft.opacity(0.6))
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if badge > 0 {
                                Circle()
                                    .fill(palette.danger)
                                    .frame(width: 7, height: 7)
                                    .offset(x: -7, y: 7)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(badge > 0 ? "\(tab.title)，\(badge) 项待处理" : tab.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("duo-rail-tab-\(tab.rawValue)")
            }

            Spacer(minLength: 8)

            if !omitsTrailingActions {
                Button {
                    HCHaptics.light()
                    onOpenSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .hcFont(.body, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索")
                .accessibilityIdentifier("duo-rail-search")

                Button {
                    HCHaptics.light()
                    onNewChat()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .hcFont(.body, weight: .semibold)
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(palette.accent))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canCreateSession)
                .opacity(canCreateSession ? 1 : 0.45)
                .accessibilityLabel("新建对话")
                .accessibilityIdentifier("duo-rail-new-chat")
            }
        }
        .padding(.vertical, 12)
        .frame(width: HCDuoAdaptiveLayoutPolicy.collapsedIconRailWidth)
        .frame(maxHeight: .infinity)
        .background(palette.groupedBackground)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(palette.border.opacity(0.6))
                .frame(width: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("极窄侧边栏图标轨")
        .accessibilityIdentifier("duo-collapsed-icon-rail")
    }
}

/// Optional vertical Liquid Glass trailing thumb action rail (`48pt` wide) exclusively for
/// unfolded landscape iPhone Duo when `AppearancePreferences.duoTrailingActionRail` is enabled.
/// Owns New Chat, Search, and Settings without duplicating them in the left sidebar footer/bar.
struct DuoTrailingActionRail: View {
    let pendingInboxCount: Int
    let canCreateSession: Bool
    let onNewChat: () -> Void
    let onSearch: () -> Void
    let onSettings: () -> Void

    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 10) {
            Button {
                HCHaptics.light()
                onNewChat()
            } label: {
                Image(systemName: "square.and.pencil")
                    .hcFont(.body, weight: .semibold)
                    .foregroundStyle(.white)
                    .frame(width: HCDuoAdaptiveLayoutPolicy.trailingActionRailWidth, height: HCDuoAdaptiveLayoutPolicy.trailingActionRailWidth)
                    .background(Circle().fill(palette.accent))
                    .shadow(color: palette.accent.opacity(0.28), radius: 8, y: 3)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canCreateSession)
            .opacity(canCreateSession ? 1 : 0.45)
            .accessibilityLabel("新建对话")
            .accessibilityIdentifier("duo-trailing-rail-new-chat")

            utilityCapsule
        }
        .frame(width: HCDuoAdaptiveLayoutPolicy.trailingActionRailWidth)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("右侧快捷动作轨")
        .accessibilityIdentifier("duo-trailing-action-rail")
    }

    @ViewBuilder
    private var utilityCapsule: some View {
        let buttons = VStack(spacing: 0) {
            Button {
                HCHaptics.light()
                onSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .hcFont(.body, weight: .medium)
                    .foregroundStyle(palette.textPrimary)
                    .frame(width: HCDuoAdaptiveLayoutPolicy.trailingActionRailWidth, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索")
            .accessibilityIdentifier("duo-trailing-rail-search")

            Rectangle()
                .fill(palette.border.opacity(0.45))
                .frame(width: 24, height: 0.5)

            Button {
                HCHaptics.selection()
                onSettings()
            } label: {
                Image(systemName: "gearshape")
                    .hcFont(.body, weight: .medium)
                    .foregroundStyle(palette.textPrimary)
                    .frame(width: HCDuoAdaptiveLayoutPolicy.trailingActionRailWidth, height: 44)
                    .overlay(alignment: .topTrailing) {
                        if pendingInboxCount > 0 {
                            Circle()
                                .fill(palette.danger)
                                .frame(width: 7, height: 7)
                                .offset(x: -10, y: 8)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(pendingInboxCount > 0 ? "设置，\(pendingInboxCount) 项待处理" : "设置")
            .accessibilityIdentifier("duo-trailing-rail-settings")
        }

        if reduceTransparency {
            buttons
                .background(Capsule(style: .continuous).fill(palette.groupedCard))
                .overlay(Capsule(style: .continuous).strokeBorder(palette.border.opacity(0.75), lineWidth: 0.8))
                .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
        } else {
            buttons
                .hcLiquidGlass(in: Capsule(style: .continuous), interactive: true)
                .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
        }
    }
}
