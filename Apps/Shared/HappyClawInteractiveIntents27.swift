import AppIntents
import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatures
import HappyClawFeatureSupport
import HappyClawKit
import SwiftUI

// MARK: - Pending Inbox Interactive Snippet Snapshot (Idempotent Pure Read)

/// Pure, side-effect-free snapshot rendered by `HCPendingInboxSnippetIntent`.
struct HCPendingInboxCardSnapshot: Sendable, Equatable {
    enum State: Sendable, Equatable {
        case locked
        case signedOut
        case ready
    }

    struct Item: Identifiable, Sendable, Equatable {
        let id: String
        let kind: PendingInboxItem.Kind
        let title: String
        let subtitle: String
    }

    static let defaultMaxItems = 3

    let state: State
    let actionableCount: Int
    let runningCount: Int
    let totalCount: Int
    let topItems: [Item]

    var overflowCount: Int {
        max(0, totalCount - topItems.count)
    }

    var summaryDialog: IntentDialog {
        switch state {
        case .locked:
            return IntentDialog("HappyClaw 已锁定，请打开应用解锁后查看待处理事项。")
        case .signedOut:
            return IntentDialog("尚未连接 HappyClaw，请先登录后查看待处理事项。")
        case .ready:
            if actionableCount > 0 {
                return IntentDialog("当前有 \(actionableCount) 项待处理事项。")
            }
            if runningCount > 0 {
                return IntentDialog("当前有 \(runningCount) 项任务正在运行，暂无待确认事项。")
            }
            return IntentDialog("当前没有待处理事项。")
        }
    }

    @MainActor
    static func captureActive(maxItems: Int = defaultMaxItems) -> HCPendingInboxCardSnapshot {
        capture(in: AppEnvironment.active, appLock: .shared, maxItems: maxItems)
    }

    /// Captures a fail-closed, side-effect-free snapshot from the provided environment & lock state.
    @MainActor
    static func capture(
        in environment: AppEnvironment?,
        appLock: AppLockCoordinator,
        maxItems: Int = defaultMaxItems
    ) -> HCPendingInboxCardSnapshot {
        guard !appLock.effectiveIsLocked else {
            return HCPendingInboxCardSnapshot(
                state: .locked,
                actionableCount: 0,
                runningCount: 0,
                totalCount: 0,
                topItems: []
            )
        }
        guard let session = environment?.currentSession,
              !session.isClosed,
              session.hasVerifiedOwnership,
              case .connected = session.store.connectionState else {
            return HCPendingInboxCardSnapshot(
                state: .signedOut,
                actionableCount: 0,
                runningCount: 0,
                totalCount: 0,
                topItems: []
            )
        }
        return fromInboxItems(session.store.inboxItems, maxItems: maxItems)
    }

    static func fromInboxItems(
        _ items: [PendingInboxItem],
        maxItems: Int = defaultMaxItems
    ) -> HCPendingInboxCardSnapshot {
        let clampedLimit = max(0, maxItems)
        let actionable = PendingInbox.actionableCount(in: items)
        let running = PendingInbox.runningCount(in: items)
        let preview = items.prefix(clampedLimit).map { item in
            Item(
                id: item.id,
                kind: item.kind,
                title: item.title,
                subtitle: item.subtitle
            )
        }
        return HCPendingInboxCardSnapshot(
            state: .ready,
            actionableCount: actionable,
            runningCount: running,
            totalCount: items.count,
            topItems: preview
        )
    }
}

// MARK: - Interactive Snippet View & Control Intent

/// Background control intent invoked by the snippet's "刷新状态" button.
/// Performs the state refresh and returns `.result()`; the system automatically re-runs
/// `HCPendingInboxSnippetIntent.perform()` to redraw with fresh data.
struct HCRefreshPendingInboxIntent: AppIntent {
    static let title: LocalizedStringResource = "刷新待处理状态"
    static let description = IntentDescription("在后台刷新 HappyClaw 待处理收件箱快照。")
    static var isDiscoverable: Bool { false }
    static var supportedModes: IntentModes { .background }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        guard !AppLockCoordinator.shared.effectiveIsLocked,
              let session = AppEnvironment.active?.currentSession,
              !session.isClosed,
              session.hasVerifiedOwnership,
              case .connected = session.store.connectionState else {
            return .result()
        }
        await session.store.refreshInbox(skipWorkspacesRefresh: true)
        return .result()
    }
}

/// Compact native SwiftUI card rendered inside Siri / Shortcuts interactive snippets.
struct HCPendingInboxSnippetView: View {
    let snapshot: HCPendingInboxCardSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
            headerRow
            Divider()
            contentSection
            actionRow
        }
        .padding(HappyClawSpacing.md.value)
    }

    private var headerRow: some View {
        HStack(spacing: HappyClawSpacing.sm.value) {
            Label("待处理收件箱", systemImage: "tray.full.fill")
                .font(Font.hc(.title))
            Spacer(minLength: HappyClawSpacing.sm.value)
            statusBadge
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch snapshot.state {
        case .locked:
            Text("已锁定")
                .font(Font.hc(.caption))
                .foregroundStyle(.secondary)
        case .signedOut:
            Text("未登录")
                .font(Font.hc(.caption))
                .foregroundStyle(.secondary)
        case .ready:
            if let badge = PendingInbox.badgeText(for: snapshot.actionableCount) {
                Text("\(badge) 项待处理")
                    .font(Font.hc(.caption, weight: .semibold))
                    .foregroundStyle(.orange)
            } else if snapshot.runningCount > 0 {
                Text("\(snapshot.runningCount) 项运行中")
                    .font(Font.hc(.caption))
                    .foregroundStyle(.secondary)
            } else {
                Text("已清零")
                    .font(Font.hc(.caption))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        switch snapshot.state {
        case .locked:
            Label("HappyClaw 已锁定，请打开应用解锁查看。", systemImage: "lock.fill")
                .font(Font.hc(.meta))
                .foregroundStyle(.secondary)
        case .signedOut:
            Label("尚未连接 HappyClaw 账号。", systemImage: "person.crop.circle.badge.exclamationmark")
                .font(Font.hc(.meta))
                .foregroundStyle(.secondary)
        case .ready:
            if snapshot.topItems.isEmpty {
                Label("当前没有待处理工单或审批。", systemImage: "checkmark.circle")
                    .font(Font.hc(.meta))
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: HappyClawSpacing.sm.value) {
                    ForEach(snapshot.topItems) { item in
                        HStack(alignment: .top, spacing: HappyClawSpacing.sm.value) {
                            Image(systemName: Self.symbolName(for: item.kind))
                                .font(Font.hc(.meta))
                                .foregroundStyle(Self.tintColor(for: item.kind))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(Font.hc(.meta, weight: .medium))
                                    .lineLimit(1)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle)
                                        .font(Font.hc(.caption))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    if snapshot.overflowCount > 0 {
                        Text("另有 \(snapshot.overflowCount) 项可在应用内查看")
                            .font(Font.hc(.caption))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var actionRow: some View {
        HStack(spacing: HappyClawSpacing.sm.value) {
            Button(intent: ViewHappyClawPending()) {
                Label("打开待处理", systemImage: "arrow.up.forward.app")
                    .font(Font.hc(.caption, weight: .medium))
            }
            .buttonStyle(.borderedProminent)

            Button(intent: HCRefreshPendingInboxIntent()) {
                Label("刷新状态", systemImage: "arrow.clockwise")
                    .font(Font.hc(.caption, weight: .medium))
            }
            .buttonStyle(.bordered)
        }
        .padding(.top, HappyClawSpacing.xs.value)
    }

    private static func symbolName(for kind: PendingInboxItem.Kind) -> String {
        switch kind {
        case .question: return "questionmark.circle.fill"
        case .approval: return "checkmark.shield.fill"
        case .failure: return "exclamationmark.triangle.fill"
        case .running: return "bolt.circle.fill"
        }
    }

    private static func tintColor(for kind: PendingInboxItem.Kind) -> Color {
        switch kind {
        case .question: return .blue
        case .approval: return .orange
        case .failure: return .red
        case .running: return .green
        }
    }
}

/// Idempotent, side-effect-free `SnippetIntent` rendering the pending inbox overview card.
struct HCPendingInboxSnippetIntent: SnippetIntent {
    static let title: LocalizedStringResource = "待处理收件箱卡片"

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ShowsSnippetView {
        let snapshot = HCPendingInboxCardSnapshot.captureActive()
        return .result(view: HCPendingInboxSnippetView(snapshot: snapshot))
    }
}

/// Entry-point App Intent returning the live interactive pending inbox snippet card in the background.
struct HCShowPendingInboxCardIntent: AppIntent {
    static let title: LocalizedStringResource = "查看待处理卡片"
    static let description = IntentDescription("以交互式卡片展示 HappyClaw 当前待处理工单与审批概览。")
    static var supportedModes: IntentModes { .background }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetIntent {
        let snapshot = HCPendingInboxCardSnapshot.captureActive()
        return .result(
            dialog: snapshot.summaryDialog,
            snippetIntent: HCPendingInboxSnippetIntent()
        )
    }
}

// MARK: - iOS / macOS 27 Long-Running Cancellable Background Task Intent

#if compiler(>=6.4)
@available(iOS 27.0, macOS 27.0, *)
final class HCBackgroundTaskCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedReason: IntentCancellationReason?

    var reason: IntentCancellationReason? {
        lock.withLock { recordedReason }
    }

    func record(_ reason: IntentCancellationReason) {
        lock.withLock {
            if recordedReason == nil {
                recordedReason = reason
            }
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
struct HCDispatchBackgroundTaskIntent: AppIntent, LongRunningIntent, CancellableIntent {
    static let title: LocalizedStringResource = "在后台执行 HappyClaw 任务"
    static let description = IntentDescription("在系统托管后台任务中向指定工作区派发提示词，并自动同步执行进度。")
    static var supportedModes: IntentModes { .background }
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "工作区") var workspace: String
    @Parameter(title: "提示词") var prompt: String
    @Parameter(title: "新会话", default: true) var newSession: Bool

    init() {}

    init(workspace: String, prompt: String, newSession: Bool = true) {
        self.workspace = workspace
        self.prompt = prompt
        self.newSession = newSession
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmedWorkspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWorkspace.isEmpty, !trimmedPrompt.isEmpty else {
            throw HappyClawIntentRouter.IntentFailure.unavailable
        }

        progress.totalUnitCount = 3
        progress.completedUnitCount = 0
        progress.localizedDescription = "准备后台派发 HappyClaw 任务…"
        progress.localizedAdditionalDescription = trimmedWorkspace

        let cancellationBox = HCBackgroundTaskCancellationBox()

        let dialogMessage: String = try await performBackgroundTask(options: []) {
            try Task.checkCancellation()
            self.progress.completedUnitCount = 1
            self.progress.localizedDescription = "正在连接工作区并派发任务…"

            let route = HCSystemRoute.newTask(
                workspace: trimmedWorkspace,
                prompt: trimmedPrompt,
                newSession: self.newSession
            )
            try await HappyClawIntentRouter.run(route, send: true)

            try Task.checkCancellation()
            self.progress.completedUnitCount = 2
            self.progress.localizedDescription = "正在确认任务已提交…"

            if cancellationBox.reason != nil {
                throw CancellationError()
            }

            self.progress.completedUnitCount = 3
            self.progress.localizedDescription = "任务已派发到 HappyClaw"
            return "已在后台将任务派发到 \(trimmedWorkspace)。"
        } onCancel: { reason in
            cancellationBox.record(reason)
            let detail = Self.cancellationDetail(for: reason, workspace: trimmedWorkspace)
            HCDiagnosticSink.record(
                category: .app,
                level: reason == .timeout ? .warning : .info,
                title: "Background App Intent cancelled",
                detail: detail
            )
        }

        return .result(dialog: IntentDialog("\(dialogMessage)"))
    }

    static func cancellationDetail(
        for reason: IntentCancellationReason,
        workspace: String
    ) -> String {
        if reason == .timeout {
            return "reason=timeout workspace=\(workspace)"
        }
        if reason == .userCancelled {
            return "reason=userCancelled workspace=\(workspace)"
        }
        return "reason=\(reason.debugDescription) workspace=\(workspace)"
    }
}
#endif
