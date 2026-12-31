import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#endif

/// One-shot attachment action requested from the compact floating capsule's `+` menu.
enum CompactAttachAction: Equatable, Sendable {
    case uploadFile
    case photoLibrary
    case camera
}

/// Per-chat coordinator for compact floating corner chrome (strictly gated to compact iPhone width).
/// Side-effect-free `init()` so it can live inside `ChatFeatureView`'s `Coordinators` box.
@MainActor
@Observable
final class HCCompactFloatingController {
    var state: CompactFloatingChromeState = .initial
    var hasDraft = false
    var hasAttachments = false
    var hasBlockingFooter = false
    var hasQueuedItems = false
    var hasReplyQuote = false
    var isAttachMenuPresented = false
    var pendingFocusRequest: UUID?
    var pendingAttachAction: CompactAttachAction?

    init() {}

    func inputs(
        preferenceEnabled: Bool,
        isCompactWidth: Bool,
        hasActiveSession: Bool,
        isSearchBarVisible: Bool,
        isFocused: Bool
    ) -> CompactFloatingChromeInputs {
        CompactFloatingChromeInputs(
            preferenceEnabled: preferenceEnabled,
            isCompactWidth: isCompactWidth,
            hasActiveSession: hasActiveSession,
            isHostedSheet: false,
            isSearchBarVisible: isSearchBarVisible,
            isFocused: isFocused,
            hasDraft: hasDraft,
            hasAttachments: hasAttachments,
            hasAutocompleteMenu: false,
            hasBlockingFooterContent: hasBlockingFooter,
            hasQueuedItems: hasQueuedItems,
            hasReplyQuote: hasReplyQuote,
            isAttachMenuPresented: isAttachMenuPresented
        )
    }

    func expandAndFocus(now: Date = .now) {
        state.expandManually(now: now)
        pendingFocusRequest = UUID()
    }

    func expandAndAttach(_ action: CompactAttachAction, now: Date = .now) {
        state.expandManually(now: now)
        pendingAttachAction = action
    }

    func takeFocus(_ id: UUID) -> Bool {
        guard pendingFocusRequest == id else { return false }
        pendingFocusRequest = nil
        return true
    }

    func takeAttachAction() -> CompactAttachAction? {
        defer { pendingAttachAction = nil }
        return pendingAttachAction
    }

    func resetForConversationSwitch() {
        state.collapseImmediately()
        hasDraft = false
        hasAttachments = false
        hasBlockingFooter = false
        hasQueuedItems = false
        hasReplyQuote = false
        isAttachMenuPresented = false
        pendingFocusRequest = nil
        pendingAttachAction = nil
    }
}

#if canImport(UIKit)
// MARK: - Top-Left Minimalist Liquid Glass Capsule

/// Compact top-left Liquid Glass capsule holding Back + Context Usage Ring + `•••` More menu.
/// Sized strictly to its intrinsic width so trailing space stays 100% pass-through.
struct ChatCompactTopCapsule: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hcPalette) private var palette
    let onToggleSearch: () -> Void
    let onOpenInspector: () -> Void

    private var strokeColor: Color {
        palette.isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                HCHaptics.light()
                dismiss()
            } label: {
                Image(systemName: "chevron.backward")
                    .hcScaledFont(size: 16, weight: .semibold)
                    .foregroundStyle(palette.textPrimary)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回会话列表")
            .accessibilityIdentifier("compact-floating-back")

            ChatCompactContextRingButton(onOpenInspector: onOpenInspector)

            ChatMoreActionsMenu(
                onToggleSearch: onToggleSearch,
                onOpenInspector: onOpenInspector,
                compactStyle: true
            )
            .accessibilityIdentifier("compact-floating-more")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(minHeight: HCComposerHitTarget.minimum)
        .hcLiquidGlass(in: Capsule(), interactive: false)
        .overlay(Capsule().strokeBorder(strokeColor, lineWidth: 0.75))
        .accessibilityIdentifier("compact-floating-top-capsule")
    }
}

/// Isolated leaf reader for session context usage and connection state inside the top-left capsule.
private struct ChatCompactContextRingButton: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let onOpenInspector: () -> Void

    private func strokeColor(for tone: CompactContextRingTone) -> Color {
        switch tone {
        case .normal: return palette.accent
        case .warning: return palette.warning
        case .critical: return palette.danger
        }
    }

    private func textColor(for tone: CompactContextRingTone) -> Color {
        switch tone {
        case .normal: return palette.textPrimary
        case .warning: return palette.warning
        case .critical: return palette.danger
        }
    }

    var body: some View {
        let usage = scene.activeContextUsage
        let usedPercent = usage?.percentage.map { min(100, max(0, Int($0.rounded()))) }
        let isConnected = store.wsConnected
        let isRunning = scene.isActiveSessionRunning

        Button {
            HCHaptics.light()
            onOpenInspector()
        } label: {
            ZStack {
                if !isConnected {
                    Image(systemName: "wifi.slash")
                        .hcScaledFont(size: 13, weight: .semibold)
                        .foregroundStyle(palette.warning)
                } else if let usedPercent {
                    let tone = CompactContextRingTone.resolve(usedPercent: usedPercent)
                    let progress = CompactContextRingTone.progress(usedPercent: usedPercent)
                    Circle()
                        .stroke(palette.textPrimary.opacity(0.16), lineWidth: 2.2)
                        .padding(3)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(
                            strokeColor(for: tone),
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .padding(3)
                    Text("\(usedPercent)")
                        .hcFont(.micro, weight: .bold)
                        .monospacedDigit()
                        .foregroundStyle(textColor(for: tone))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 4)
                } else {
                    if isRunning {
                        Circle()
                            .stroke(palette.accent.opacity(0.55), lineWidth: 1.8)
                            .padding(3)
                    }
                    Image(systemName: "info.circle")
                        .hcScaledFont(size: 16, weight: .medium)
                        .foregroundStyle(isRunning ? palette.accent : palette.textPrimary)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .frame(width: 34, height: 34)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityText(isConnected: isConnected, usedPercent: usedPercent))
        .accessibilityIdentifier("compact-floating-context")
    }

    private func accessibilityText(isConnected: Bool, usedPercent: Int?) -> String {
        if !isConnected {
            return "连接已断开，打开会话详情"
        }
        if let usedPercent {
            return "上下文已使用 \(usedPercent)%，剩余 \(max(0, 100 - usedPercent))%，打开会话详情"
        }
        return "打开会话详情"
    }
}

// MARK: - Bottom-Right Minimalist Floating Capsule + Optional Stop + Independent ↓ Scroll Button

/// Compact bottom-right floating action cluster (STRICTLY NO voice or phone buttons).
/// Contains only:
/// - Optional danger `Stop` button while generating
/// - Floating Liquid Glass capsule with Attachment `+` and Compose expand icon
/// - Independent circular `↓` scroll-to-bottom button when scrolled up
struct ChatCompactBottomCluster: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glassNS

    let scroll: ChatScrollController
    let onStop: () -> Void
    let onAttachAction: (CompactAttachAction) -> Void
    let onExpand: () -> Void

    private var strokeColor: Color {
        palette.isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
    }

    var body: some View {
        let isRunning = scene.isActiveSessionRunning
        let isStopping = scene.isActiveSessionStopping
        let showStop = isRunning || isStopping
        let queuedCount = scene.activeFollowUps.count
        let showScrollToBottom = scroll.showsJumpToBottom

        HCGlassEffectGroup(spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if showStop {
                    Button {
                        HCHaptics.medium()
                        onStop()
                    } label: {
                        Group {
                            if isStopping {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(palette.warning)
                            } else {
                                Image(systemName: "stop.fill")
                                    .hcScaledFont(size: 13, weight: .bold)
                                    .foregroundStyle(palette.danger)
                            }
                        }
                        .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isStopping)
                    .hcLiquidGlass(in: Circle(), interactive: true, tinted: false)
                    .overlay(Circle().strokeBorder(palette.danger.opacity(0.32), lineWidth: 0.9))
                    .hcGlassMorphID("compact-stop", in: glassNS)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .accessibilityLabel(isStopping ? "正在停止生成" : "停止生成")
                    .accessibilityIdentifier("compact-floating-stop")
                }

                // Pure floating pill: strictly Attachment `+` menu and Compose expand icon.
                // Voice and phone controls are strictly excluded (FLP-463).
                HStack(spacing: 4) {
                    Menu {
                        if scene.selectedWorkspace != nil {
                            Button {
                                HCHaptics.light()
                                scene.showWorkspaceFilesSheet = true
                            } label: {
                                Label("浏览工作区文件", systemImage: "folder")
                            }
                        }
                        Button {
                            HCHaptics.light()
                            onAttachAction(.uploadFile)
                        } label: {
                            Label("上传文件", systemImage: "doc.badge.plus")
                        }
                        Button {
                            HCHaptics.light()
                            onAttachAction(.photoLibrary)
                        } label: {
                            Label("从相册选择", systemImage: "photo.on.rectangle.angled")
                        }
                        .disabled(scene.composerAttachments.count >= 10)
                        if CameraImagePickerSheet.isCameraAvailable {
                            Button {
                                HCHaptics.light()
                                onAttachAction(.camera)
                            } label: {
                                Label("拍照添加图片", systemImage: "camera")
                            }
                            .disabled(scene.composerAttachments.count >= 10)
                        }
                    } label: {
                        Image(systemName: "plus")
                            .hcScaledFont(size: 18, weight: .medium)
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 38, height: 36)
                            .contentShape(Circle())
                    }
                    .hcQuietMenu()
                    .accessibilityLabel("添加附件")
                    .accessibilityIdentifier("compact-floating-attach")

                    Button {
                        HCHaptics.light()
                        onExpand()
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "square.and.pencil")
                                .hcScaledFont(size: 16, weight: .semibold)
                                .foregroundStyle(isRunning ? palette.accent : palette.textPrimary)
                                .frame(width: 38, height: 36)
                                .background(
                                    Circle()
                                        .fill(isRunning ? palette.accent.opacity(palette.isDark ? 0.22 : 0.14) : Color.clear)
                                )
                                .contentShape(Circle())

                            if queuedCount > 0 {
                                Text("\(queuedCount)")
                                    .hcFont(.micro, weight: .bold)
                                    .monospacedDigit()
                                    .foregroundStyle(palette.onAccent)
                                    .padding(.horizontal, 4)
                                    .frame(minWidth: 16, minHeight: 16)
                                    .background(palette.accent, in: Capsule())
                                    .offset(x: 2, y: -2)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isRunning ? "展开输入框追问或插队" : "展开输入框撰写消息")
                    .accessibilityIdentifier("compact-floating-compose")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(minHeight: HCComposerHitTarget.minimum)
                .hcLiquidGlass(in: Capsule(), interactive: false)
                .overlay(Capsule().strokeBorder(strokeColor, lineWidth: 0.75))
                .hcGlassMorphID("compact-pill", in: glassNS)
                .accessibilityIdentifier("compact-floating-composer-capsule")

                if showScrollToBottom {
                    Button {
                        scroll.perform(.followBottom)
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "arrow.down")
                                .hcScaledFont(size: 15, weight: .bold)
                                .foregroundStyle(palette.textPrimary)
                                .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
                                .contentShape(Circle())

                            if scroll.unseenCount > 0 {
                                Text(scroll.unseenCount > 99 ? "99+" : "\(scroll.unseenCount)")
                                    .font(Font.hc(.micro, weight: .bold).monospacedDigit())
                                    .contentTransition(.numericText())
                                    .foregroundStyle(palette.onAccent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(palette.accent))
                                    .offset(x: 4, y: -4)
                            } else if scroll.hasUnseenBottomContent {
                                Circle()
                                    .fill(palette.accent)
                                    .frame(width: 9, height: 9)
                                    .offset(x: -4, y: 4)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .hcLiquidGlass(in: Circle(), interactive: true, tinted: scroll.hasUnseenBottomContent || scroll.unseenCount > 0)
                    .overlay(Circle().strokeBorder(strokeColor, lineWidth: 0.75))
                    .hcGlassMorphID("compact-scroll-bottom", in: glassNS)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .accessibilityLabel(scroll.unseenCount > 0 ? "有 \(scroll.unseenCount) 条新消息，点击回到底部" : "快速回到底部最新消息")
                    .accessibilityIdentifier("compact-floating-scroll-bottom")
                }
            }
        }
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showStop)
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showScrollToBottom)
    }
}

/// Zero-size isolated observer that keeps `HCCompactFloatingController` synced with draft boundaries,
/// attachments, queued follow-ups, reply quote, and blocking approval banners without subscribing
/// outer `ChatFeatureView.body` to raw `composerText` or `workItemsStore`.
struct ChatCompactFloatingObservers: View {
    @Environment(SceneSession.self) private var scene
    let controller: HCCompactFloatingController
    let onSettled: () -> Void

    var body: some View {
        let hasDraft = !scene.composerDraftBoundaries.isEmpty
        let hasAttachments = !scene.composerAttachments.isEmpty || !scene.composerPastedBlocks.isEmpty
        let hasQueued = !scene.activeFollowUps.isEmpty
        let hasReplyQuote = scene.replyingToMessage != nil
        let workItemsStore = scene.accountSession?.workItemsStore
        let workspaceJid = scene.selectedWorkspaceJid
        let workspaceItems = workspaceJid.flatMap { workItemsStore?.itemsByWorkspace[$0] } ?? []
        let hasBlockingApproval = !WorkItemApprovalBannerPolicy.candidates(
            needsMeItems: workItemsStore?.needsMeItems ?? [],
            workspaceItems: workspaceItems,
            activeWorkspaceJid: workspaceJid,
            activeSessionId: scene.selectedSessionId
        ).isEmpty

        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: hasDraft, initial: true) { _, next in
                if controller.hasDraft != next {
                    controller.hasDraft = next
                    if !next { onSettled() }
                }
            }
            .onChange(of: hasAttachments, initial: true) { _, next in
                if controller.hasAttachments != next {
                    controller.hasAttachments = next
                    if !next { onSettled() }
                }
            }
            .onChange(of: hasQueued, initial: true) { _, next in
                if controller.hasQueuedItems != next {
                    controller.hasQueuedItems = next
                    if !next { onSettled() }
                }
            }
            .onChange(of: hasReplyQuote, initial: true) { _, next in
                if controller.hasReplyQuote != next {
                    controller.hasReplyQuote = next
                    if !next { onSettled() }
                }
            }
            .onChange(of: hasBlockingApproval, initial: true) { _, next in
                if controller.hasBlockingFooter != next {
                    controller.hasBlockingFooter = next
                    if !next { onSettled() }
                }
            }
    }
}
#endif
