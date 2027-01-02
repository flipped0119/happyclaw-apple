import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

extension ChatFeatureView {
    var readingColumnPaddingInsets: EdgeInsets {
        #if canImport(UIKit)
        guard isRegularWidth else {
            return EdgeInsets(top: 0, leading: horizontalPadding, bottom: 0, trailing: horizontalPadding)
        }
        return HCDuoOuterLayoutPolicy.regularColumnHorizontalPadding(
            safeWidth: CGFloat(horizontalSafeAreaMetrics.safeWidth),
            leadingSafeArea: CGFloat(horizontalSafeAreaMetrics.leading),
            trailingSafeArea: CGFloat(horizontalSafeAreaMetrics.trailing),
            isRegularWidth: true,
            verticalToolbarEdge: toolbarVerticalEdge,
            columnMaxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: false),
            basePadding: horizontalPadding
        )
        #else
        return EdgeInsets(top: 0, leading: horizontalPadding, bottom: 0, trailing: horizontalPadding)
        #endif
    }

    var composerPaddingInsets: EdgeInsets {
        #if canImport(UIKit)
        guard isRegularWidth else {
            return EdgeInsets(top: 0, leading: composerHorizontalPadding, bottom: 0, trailing: composerHorizontalPadding)
        }
        return HCDuoOuterLayoutPolicy.regularColumnHorizontalPadding(
            safeWidth: CGFloat(horizontalSafeAreaMetrics.safeWidth),
            leadingSafeArea: CGFloat(horizontalSafeAreaMetrics.leading),
            trailingSafeArea: CGFloat(horizontalSafeAreaMetrics.trailing),
            isRegularWidth: true,
            verticalToolbarEdge: toolbarVerticalEdge,
            columnMaxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: false),
            basePadding: composerHorizontalPadding
        )
        #else
        return EdgeInsets(top: 0, leading: composerHorizontalPadding, bottom: 0, trailing: composerHorizontalPadding)
        #endif
    }

    private var showsStandaloneInspectorToolbarButton: Bool {
        HCDuoAdaptiveLayoutPolicy.showsStandaloneInspectorToolbarButton(
            hasActiveSession: scene.activeSessionKey != nil,
            isRegularWidth: isRegularWidth,
            hasVerticalSystemToolbar: toolbarVerticalEdge != nil
        )
    }

    /// Hoists `#available` out of `@ToolbarContentBuilder` to avoid Xcode 27.2 Release `-O`
    /// `ToolbarContentBuilder.buildLimitedAvailability` link failures (see `ChatTraceStyle.swift`).
    @ViewBuilder
    func applyingChatToolbar<V: View>(to view: V) -> some View {
        let minimizationPolicy = Self.toolbarMinimizationPolicy(
            isRegularWidth: isRegularWidth,
            isCompactFloatingEligible: isCompactTopFloatingEligible
        )
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            view
                .hcToolbar(plainGlyphsOnMac: true) { chatToolbar27 }
                .hcToolbarMinimizationBehavior(minimizationPolicy)
        } else if #available(iOS 26.0, macOS 26.0, *) {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbar26 }
        } else {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbarLegacy }
        }
        #else
        if #available(iOS 26.0, macOS 26.0, *) {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbar26 }
        } else {
            view.hcToolbar(plainGlyphsOnMac: true) { chatToolbarLegacy }
        }
        #endif
    }

    #if canImport(UIKit)
    private var titleCapsuleCenterCompensation: CGFloat {
        guard isRegularWidth else { return 0 }
        let shift = HCDuoOuterLayoutPolicy.regularColumnHorizontalShift(
            safeWidth: CGFloat(horizontalSafeAreaMetrics.safeWidth),
            leadingSafeArea: CGFloat(horizontalSafeAreaMetrics.leading),
            trailingSafeArea: CGFloat(horizontalSafeAreaMetrics.trailing),
            isRegularWidth: true,
            verticalToolbarEdge: toolbarVerticalEdge,
            columnMaxWidth: HCReadingColumnPolicy.contentMaxWidth(isMac: false),
            basePadding: horizontalPadding
        )
        return (shift * 0.75).rounded()
    }
    #endif

    #if compiler(>=6.4)
    @available(iOS 27.0, macOS 27.0, *)
    @ToolbarContentBuilder
    private var chatToolbar27: some ToolbarContent {
        #if canImport(UIKit)
        if let collapsedSidebarExpandAction {
            ToolbarItem(placement: .topBarLeading) {
                collapsedSidebarToolbarButton(collapsedSidebarExpandAction)
            }
            .visibilityPriority(.high)
        }
        ToolbarItem(placement: .principal) {
            ChatTitleCapsule()
                .offset(x: titleCapsuleCenterCompensation)
        }
        .contentMarginsRemoved()
        .sharedBackgroundVisibility(.hidden)
        .visibilityPriority(.high)
        #endif

        if scene.selectedWorkspace != nil {
            ToolbarItem(placement: .primaryAction) {
                chatFilesToolbarButton
            }
            .visibilityPriority(.automatic)
        }

        // Inspector is also reachable from the More menu & ⌥⌘I; omit standalone `ⓘ` on Duo's
        // vertical edge toolbar and compact widths to prevent right-thumb mistaps (FLP-553).
        if showsStandaloneInspectorToolbarButton {
            ToolbarItem(placement: .primaryAction) {
                inspectorToolbarButton()
            }
            .visibilityPriority(.low)
        }

        if scene.selectedWorkspace != nil || showsStandaloneInspectorToolbarButton {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }

        ToolbarItem(placement: .primaryAction) {
            chatMoreActionsToolbarMenu
        }
        .visibilityPriority(.high)
    }
    #endif

    @available(iOS 26.0, macOS 26.0, *)
    @ToolbarContentBuilder
    private var chatToolbar26: some ToolbarContent {
        #if canImport(UIKit)
        if let collapsedSidebarExpandAction {
            ToolbarItem(placement: .topBarLeading) {
                collapsedSidebarToolbarButton(collapsedSidebarExpandAction)
            }
        }
        ToolbarItem(placement: .principal) {
            ChatTitleCapsule()
        }
        .sharedBackgroundVisibility(.hidden)
        #endif

        ToolbarItemGroup(placement: .primaryAction) {
            if scene.selectedWorkspace != nil {
                chatFilesToolbarButton
            }
            if showsStandaloneInspectorToolbarButton {
                inspectorToolbarButton()
            }
            chatMoreActionsToolbarMenu
        }
    }

    @ToolbarContentBuilder
    private var chatToolbarLegacy: some ToolbarContent {
        #if canImport(UIKit)
        if let collapsedSidebarExpandAction {
            ToolbarItem(placement: .topBarLeading) {
                collapsedSidebarToolbarButton(collapsedSidebarExpandAction)
            }
        }
        ToolbarItem(placement: .principal) {
            ChatTitleCapsule()
        }
        #endif

        ToolbarItemGroup(placement: .primaryAction) {
            if scene.selectedWorkspace != nil {
                chatFilesToolbarButton
            }
            // 检查器的一键入口：原来只能从「更多」菜单里点，菜单收起动画结束后才开始呈现，
            // 体感就是「点了没反应」。菜单里的入口保留。
            if showsStandaloneInspectorToolbarButton {
                inspectorToolbarButton()
            }
            chatMoreActionsToolbarMenu
        }
    }

    #if canImport(UIKit)
    private func collapsedSidebarToolbarButton(_ action: HCSidebarCollapseAction) -> some View {
        Button {
            HCHaptics.light()
            action.perform()
        } label: {
            Image(systemName: HCDuoHomeLayoutPolicy.sidebarToggleSymbolName)
                .foregroundStyle(palette.textPrimary)
        }
        .tint(palette.textPrimary)
        .accessibilityLabel("显示边栏")
        .accessibilityIdentifier("collapsed-rail-expand")
    }
    #endif

    private var chatFilesToolbarButton: some View {
        Button {
            HCHaptics.light()
            scene.showWorkspaceFilesSheet = true
        } label: {
            Label("文件", systemImage: "folder")
        }
        .help("工作区文件与 Git 变更")
        .accessibilityLabel("工作区文件与 Git 变更")
        .accessibilityIdentifier("chat-files-button")
    }
}
