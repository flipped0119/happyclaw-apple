import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Isolated 1Hz elapsed-duration leaf view for SDK background tasks.
/// Running tasks tick on a 1s periodic `TimelineView`; ended tasks render static text with zero timer.
/// Placing `TimelineView` in this leaf ensures 1Hz ticks never invalidate the Dock or Sheet list.
struct BackgroundTaskElapsedLabel: View {
    @Environment(\.hcPalette) private var palette
    let startedAtMs: Int64
    let endedAtMs: Int64?
    let isRunning: Bool

    private var startedAtDate: Date {
        Date(timeIntervalSince1970: Double(startedAtMs) / 1000.0)
    }

    var body: some View {
        if startedAtMs <= 0 {
            EmptyView()
        } else if !isRunning {
            if let endMs = endedAtMs {
                let deltaMs = endMs > startedAtMs ? (endMs - startedAtMs) : 0
                let seconds = Int(clamping: deltaMs / 1000)
                label(seconds: seconds)
            } else {
                EmptyView()
            }
        } else {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let seconds = max(0, Int(context.date.timeIntervalSince(startedAtDate)))
                label(seconds: seconds)
            }
        }
    }

    private func label(seconds: Int) -> some View {
        Text(UnifiedBackgroundWorkPolicy.formatElapsed(seconds: seconds))
            .font(.caption2.monospacedDigit().weight(.medium))
            .foregroundStyle(palette.textMuted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// Pure presentation descriptor for the single floating background-work status capsule.
struct BackgroundWorkDockCapsulePresentation: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case attention
        case failed
        case running
        case neutral
    }

    let title: String
    let tone: Tone
    let isErrorOnly: Bool
    let accessibilityLabel: String
}

/// Slim (~28–30pt) floating native Liquid Glass status capsule docked above the composer.
///
/// - Data observation lives in `BackgroundWorkDockObserver`, which feeds `BackgroundWorkDockModel`
///   via versioned fingerprints so SwiftUI `body` never sorts/filters on every redraw.
/// - Empty state renders `EmptyView` with zero vertical footprint.
/// - Active tasks collapse to one slim `.glass` capsule (~28–30pt height); tapping opens
///   `BackgroundTasksSheetView` for full inspection and controls.
/// - Reports visibility changes via `onVisibilityChange` so the parent bottom dock can share
///   the exact same horizontal row with the circular `↓` jump-to-bottom button without stacking.
struct BackgroundWorkDockView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isKeyboardActive: Bool = false
    var bottomSpacing: CGFloat = 6
    var horizontalAlignment: HorizontalAlignment = Self.dockHorizontalAlignment
    var onVisibilityChange: ((Bool) -> Void)? = nil

    @State private var model = BackgroundWorkDockModel()

    static let slimCapsuleMinHeight: CGFloat = 28
    static let slimCapsuleMaxHeight: CGFloat = 30
    /// Trailing-aligned dock placement so the capsule rests above the composer's right edge
    /// and pairs beside the circular `↓` jump button at the bottom-right corner (FLP-533).
    static let dockHorizontalAlignment: HorizontalAlignment = .trailing

    var body: some View {
        let _ = model.revision
        let snapshot = model.snapshot
        let presentation: BackgroundWorkDockCapsulePresentation? = Self.shouldShowStatusCapsule(
            snapshot: snapshot,
            isKeyboardActive: isKeyboardActive
        ) ? Self.capsulePresentation(for: snapshot) : nil
        let isVisible = presentation != nil

        // Concrete zero-spacing VStack keeps `.background { BackgroundWorkDockObserver(...) }`
        // mounted when empty while occupying 0pt vertical space (`EmptyView`).
        VStack(alignment: horizontalAlignment, spacing: 0) {
            if let presentation {
                statusCapsule(presentation)
                    .padding(.bottom, bottomSpacing)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            } else {
                EmptyView()
            }
        }
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: isVisible)
        .onChange(of: isVisible, initial: true) { _, visible in
            onVisibilityChange?(visible)
        }
        .background {
            BackgroundWorkDockObserver(model: model)
        }
        .onDisappear {
            onVisibilityChange?(false)
            model.cancelPendingWork()
        }
    }

    private func statusCapsule(_ presentation: BackgroundWorkDockCapsulePresentation) -> some View {
        Button {
            HCHaptics.light()
            if presentation.isErrorOnly, let wsJid = scene.selectedWorkspaceJid {
                Task { await scene.accountSession?.loadWorkspaceWorkItems(workspaceJid: wsJid, force: true) }
            } else {
                scene.openBackgroundTasksSheet()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor(for: presentation.tone))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(presentation.title)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.textPrimary.opacity(0.90))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .hcScaledFont(size: 9, weight: .semibold)
                    .foregroundStyle(palette.textMuted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 18)
        }
        .hcNativeGlassButtonStyle(prominent: false, tint: nil, shape: .capsule)
        .controlSize(.mini)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityIdentifier("chat-background-work-capsule")
    }

    private func dotColor(for tone: BackgroundWorkDockCapsulePresentation.Tone) -> Color {
        switch tone {
        case .attention:
            palette.warning.opacity(palette.isDark ? 0.88 : 0.82)
        case .failed:
            palette.danger.opacity(palette.isDark ? 0.88 : 0.82)
        case .running:
            palette.accent.opacity(palette.isDark ? 0.85 : 0.80)
        case .neutral:
            palette.textMuted.opacity(0.72)
        }
    }

    static func shouldShowStatusCapsule(
        snapshot: BackgroundWorkDockSnapshot,
        isKeyboardActive: Bool
    ) -> Bool {
        guard snapshot.isVisible else { return false }
        if !isKeyboardActive {
            return true
        }
        return snapshot.summary.attention > 0 || snapshot.workspaceError != nil
    }

    static func capsulePresentation(
        for snapshot: BackgroundWorkDockSnapshot
    ) -> BackgroundWorkDockCapsulePresentation? {
        guard snapshot.isVisible else { return nil }
        if snapshot.items.isEmpty, snapshot.workspaceError != nil {
            return BackgroundWorkDockCapsulePresentation(
                title: "后台任务同步异常",
                tone: .attention,
                isErrorOnly: true,
                accessibilityLabel: "后台任务同步异常，轻点重试"
            )
        }
        let summary = snapshot.summary
        guard summary.total > 0 else { return nil }
        let title: String
        let tone: BackgroundWorkDockCapsulePresentation.Tone
        if summary.attention > 0 {
            title = "\(summary.total) 个后台任务 · \(summary.attention) 待你处理"
            tone = .attention
        } else if summary.failed > 0 {
            title = "\(summary.total) 个后台任务 · \(summary.failed) 失败"
            tone = .failed
        } else if summary.running > 0 {
            title = "\(summary.total) 个后台任务"
            tone = .running
        } else {
            title = "\(summary.total) 个后台任务"
            tone = .neutral
        }
        return BackgroundWorkDockCapsulePresentation(
            title: title,
            tone: tone,
            isErrorOnly: false,
            accessibilityLabel: "\(title)，轻点打开后台任务面板"
        )
    }

    static func statusBadgeTone(
        for status: UnifiedBackgroundStatus,
        rawSdkStatus: SessionBackgroundTaskStatus? = nil
    ) -> HCStatusTone? {
        if case .unknown = rawSdkStatus {
            return .neutral
        }
        switch status {
        case .attention: return .warning
        case .failed: return .danger
        case .completed: return .success
        case .stopped: return .neutral
        case .running: return nil
        }
    }
}

/// Zero-layout observer leaf that reads per-session store dependencies and feeds versioned inputs
/// into `BackgroundWorkDockModel`, keeping `BackgroundWorkDockView.body` completely free of
/// cross-store sorting/filtering and isolating SDK task observation strictly to `activeSessionKey`.
private struct BackgroundWorkDockObserver: View {
    @Environment(SceneSession.self) private var scene
    let model: BackgroundWorkDockModel

    private struct Trigger: Equatable {
        let sessionKey: String
        let includeDelegated: Bool
        let workItemsRevision: UInt64
        let sdkTasksRevision: UInt64
        let lastMessageId: String?
        let messageCount: Int
        let workspaceError: String?
    }

    var body: some View {
        let trigger = currentTrigger()
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                model.sync(inputs: gatherInputs())
            }
            .onChange(of: trigger, initial: true) { _, _ in
                model.sync(inputs: gatherInputs())
            }
            .task(id: scene.activeSessionKey) {
                guard let wsJid = scene.selectedWorkspaceJid,
                      let sid = scene.selectedSessionId else { return }
                await scene.accountSession?.loadBackgroundTasksIfStale(
                    workspaceJid: wsJid,
                    sessionId: sid
                )
            }
    }

    private func currentTrigger() -> Trigger {
        guard let account = scene.accountSession, !account.isClosed,
              let key = scene.activeSessionKey,
              let ws = scene.selectedWorkspace else {
            return Trigger(
                sessionKey: "",
                includeDelegated: false,
                workItemsRevision: 0,
                sdkTasksRevision: 0,
                lastMessageId: nil,
                messageCount: 0,
                workspaceError: nil
            )
        }
        let isGuest = account.store.currentUser?.role == "guest"
        let includeDelegated = !isGuest
            && (ws.workMode == "multi" || account.workItemsStore.hasKnownItems(in: ws.jid))
        let workItemsRevision = includeDelegated ? account.workItemsStore.workspaceRevisionCell(for: ws.jid).revision : 0
        let sdkCell = isGuest ? nil : account.backgroundTasksStore.cell(for: key)
        let messages = scene.activeMessages
        return Trigger(
            sessionKey: key,
            includeDelegated: includeDelegated,
            workItemsRevision: workItemsRevision,
            sdkTasksRevision: sdkCell?.revision ?? 0,
            lastMessageId: messages.last?.id,
            messageCount: messages.count,
            workspaceError: includeDelegated ? account.workItemsStore.workspaceErrors[ws.jid] : nil
        )
    }

    private func gatherInputs() -> BackgroundWorkDockInputs {
        guard let account = scene.accountSession, !account.isClosed,
              let key = scene.activeSessionKey,
              let sid = scene.selectedSessionId,
              let ws = scene.selectedWorkspace else {
            return .empty()
        }
        let isGuest = account.store.currentUser?.role == "guest"
        if isGuest {
            return .empty(sessionKey: key, sessionId: sid)
        }
        let includeDelegated = ws.workMode == "multi" || account.workItemsStore.hasKnownItems(in: ws.jid)
        let workItems = includeDelegated ? (account.workItemsStore.itemsByWorkspace[ws.jid] ?? []) : []
        let workItemsRevision = includeDelegated ? account.workItemsStore.workspaceRevisionCell(for: ws.jid).revision : 0
        let sdkCell = account.backgroundTasksStore.cell(for: key)
        let personWroteAtMs = UnifiedBackgroundWorkPolicy.lastPersonMessageAtMs(in: scene.activeMessages)
        return BackgroundWorkDockInputs(
            sessionKey: key,
            sessionId: sid,
            includeDelegated: includeDelegated,
            workItems: workItems,
            workItemsRevision: workItemsRevision,
            sdkTasks: sdkCell.tasks,
            sdkTasksRevision: sdkCell.revision,
            personWroteAtMs: personWroteAtMs,
            workspaceError: includeDelegated ? account.workItemsStore.workspaceErrors[ws.jid] : nil
        )
    }
}
