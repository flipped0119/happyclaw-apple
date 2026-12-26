import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Detail & live 64 KB log tail inspector for a single SDK background task.
///
/// - Live-tracks task status from `account.backgroundTasksStore.cell(for: sessionKey)` so
///   polling automatically fetches one final tail and stops once the task finishes.
/// - Polls every 2s only while `task.status.isRunning && task.hasOutputFile && scenePhase == .active`.
/// - Pauses auto-scroll when the user scrolls upward and lets them resume following bottom cleanly.
/// - Renders a friendly environment notice when 404/403 indicates host logs are unavailable.
struct BackgroundTaskLogDetailView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcScenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let workspaceJid: String
    let sessionId: String
    let taskId: String

    @State private var outputState: OutputViewState = .idle
    @State private var transientPollError: String?
    @State private var isLoading = false
    @State private var isFollowingBottom = true
    @State private var isUserScrolling = false
    @State private var commandExpanded = false
    @State private var copiedCommand = false
    @State private var copiedLog = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var manualFetchTask: Task<Void, Never>?
    @State private var pollRestartToken: UInt64 = 0
    @State private var requestCounter: UInt64 = 0

    private static let pollInterval: Duration = .seconds(2)
    private static let bottomAnchorID = "hc-bg-log-bottom-anchor"

    private enum OutputViewState: Equatable {
        case idle
        case loaded(BackgroundTaskOutputTail)
        case unavailableInEnvironment
        case failed(String)
    }

    private struct PollIdentity: Equatable {
        let taskId: String
        let hasOutputFile: Bool
        let isRunning: Bool
        let isSceneActive: Bool
        let pollRestartToken: UInt64
    }

    private var sessionKey: String {
        SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
    }

    private var task: SessionBackgroundTask? {
        guard let account = scene.accountSession, !account.isClosed else { return nil }
        return account.backgroundTasksStore.cell(for: sessionKey).tasks.first(where: { $0.id == taskId })
    }

    var body: some View {
        Group {
            if let task {
                detailBody(task: task)
            } else {
                ContentUnavailableView {
                    Label("任务已不可用", systemImage: "square.stack.3d.up.slash")
                } description: {
                    Text("该后台任务可能已被清理或所属会话已重置。")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvas)
            }
        }
        .navigationTitle(task?.title ?? "任务详情")
        #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func detailBody(task: SessionBackgroundTask) -> some View {
        let pollIdentity = PollIdentity(
            taskId: task.id,
            hasOutputFile: task.hasOutputFile,
            isRunning: task.status.isRunning,
            isSceneActive: scenePhase == .active,
            pollRestartToken: pollRestartToken
        )

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                metadataCard(task: task)
                if let command = task.command, !command.isEmpty {
                    commandCard(command: command)
                }
                if let summary = task.summary, !summary.isEmpty {
                    summaryCard(summary: summary)
                }
                outputSection(task: task)
            }
            .padding(16)
        }
        .background(palette.canvas)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            manualFetchTask?.cancel()
            manualFetchTask = nil
        }
        .task(id: pollIdentity) {
            guard task.hasOutputFile, scenePhase == .active, !shouldStopPolling else { return }
            await fetchOutputOnce()
            guard task.status.isRunning, scenePhase == .active, !shouldStopPolling else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.pollInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, scenePhase == .active, !shouldStopPolling else { return }
                await fetchOutputOnce()
                if shouldStopPolling { return }
            }
        }
    }

    private var shouldStopPolling: Bool {
        switch outputState {
        case .unavailableInEnvironment:
            return true
        case let .loaded(tail) where tail.binary == true:
            return true
        default:
            return false
        }
    }

    private func metadataCard(task: SessionBackgroundTask) -> some View {
        let kindLabel = UnifiedBackgroundWorkPolicy.sdkKindLabel(for: task.taskType)
        let symbolName = UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: task.taskType)
        let statusLabel = UnifiedBackgroundWorkPolicy.sdkStatusLabel(for: task.status)
        let unifiedStatus = UnifiedBackgroundWorkPolicy.unifiedStatus(for: task)
        let badgeTone = BackgroundWorkDockView.statusBadgeTone(for: unifiedStatus, rawSdkStatus: task.status) ?? .accent

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbolName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(unifiedStatus == .failed ? palette.danger : palette.accent)
                Text(task.title.isEmpty ? kindLabel : task.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HCStatusBadge(statusLabel, tone: badgeTone, showDot: task.status.isRunning)
            }

            HStack(spacing: 10) {
                Label(kindLabel, systemImage: symbolName)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                if task.startedAt > 0 && (task.status.isRunning || task.endedAt != nil) {
                    Text("·")
                        .foregroundStyle(palette.textMuted)
                    BackgroundTaskElapsedLabel(
                        startedAtMs: task.startedAt,
                        endedAtMs: task.endedAt,
                        isRunning: task.status.isRunning
                    )
                }
                if let tool = task.lastToolName, !tool.isEmpty {
                    Text("·")
                        .foregroundStyle(palette.textMuted)
                    Text(tool)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if let usage = task.usage,
               usage.totalTokens > 0 || usage.toolUses > 0 || usage.durationMs > 0 {
                Divider()
                HStack(spacing: 16) {
                    if usage.totalTokens > 0 {
                        usageMetric(label: "Tokens", value: Self.formatCount(usage.totalTokens))
                    }
                    if usage.toolUses > 0 {
                        usageMetric(label: "工具调用", value: "\(usage.toolUses)")
                    }
                    if usage.durationMs > 0 {
                        let secs = max(0, usage.durationMs / 1000)
                        usageMetric(label: "统计耗时", value: UnifiedBackgroundWorkPolicy.formatElapsed(seconds: secs))
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }

    private func usageMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .hcFont(.micro)
                .foregroundStyle(palette.textMuted)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(palette.textPrimary)
        }
    }

    private func commandCard(command: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    HCHaptics.selection()
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        commandExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .hcFont(.micro, weight: .semibold)
                            .rotationEffect(.degrees(commandExpanded ? 90 : 0))
                        Text("执行命令")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(palette.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Button {
                    HCHaptics.selection()
                    HCClipboard.copy(command)
                    markCopied(isLog: false)
                } label: {
                    Label(copiedCommand ? "已复制" : "复制", systemImage: copiedCommand ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(copiedCommand ? palette.success : palette.accent)
                }
                .buttonStyle(.plain)
            }

            Text(command)
                .font(.caption2.monospaced())
                .foregroundStyle(palette.textPrimary)
                .lineLimit(commandExpanded ? nil : 2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }

    private func summaryCard(summary: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("摘要")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
            Text(summary)
                .font(.footnote)
                .foregroundStyle(palette.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }

    private func outputSection(task: SessionBackgroundTask) -> some View {
        let loadedTail: BackgroundTaskOutputTail? = {
            if case let .loaded(tail) = outputState { return tail }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(loadedTail?.truncated == true ? "实时输出（仅显示最后 64 KB）" : "实时输出")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    if let tail = loadedTail, tail.totalBytes > 0 {
                        Text("总大小 \(Self.formatBytes(tail.totalBytes))")
                            .hcFont(.micro)
                            .monospacedDigit()
                            .foregroundStyle(palette.textMuted)
                    }
                }
                Spacer(minLength: 4)

                if let text = loadedTail?.text, !text.isEmpty {
                    Button {
                        HCHaptics.selection()
                        HCClipboard.copy(text)
                        markCopied(isLog: true)
                    } label: {
                        Label(copiedLog ? "已复制" : "复制日志", systemImage: copiedLog ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(copiedLog ? palette.success : palette.textSecondary)
                    }
                    .buttonStyle(.plain)
                }

                if task.hasOutputFile {
                    Button {
                        HCHaptics.light()
                        triggerManualFetch(isRunning: task.status.isRunning)
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading)
                }
            }

            if let transientPollError, case .loaded = outputState {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(palette.warning)
                    Text("刷新失败（\(transientPollError)），保留上次日志")
                        .font(.caption2)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                }
            }

            outputBody(task: task)
        }
    }

    @ViewBuilder
    private func outputBody(task: SessionBackgroundTask) -> some View {
        if !task.hasOutputFile {
            emptyOutputNotice(
                icon: "doc.text",
                title: "该任务未提供独立输出文件",
                detail: nil
            )
        } else {
            switch outputState {
            case .unavailableInEnvironment:
                emptyOutputNotice(
                    icon: "lock.shield",
                    title: "当前环境不可查看宿主机输出日志",
                    detail: "仅 Host 模式管理员工作区支持实时读取宿主机输出文件，或服务端尚未启用日志尾随接口。"
                )
            case let .failed(message):
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title3)
                        .foregroundStyle(palette.warning)
                    Text("暂时无法读取输出日志")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        triggerManualFetch(isRunning: task.status.isRunning)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 12)
                .hcPaperCard(cornerRadius: 14)

            case let .loaded(tail) where tail.binary == true:
                emptyOutputNotice(
                    icon: "doc.zipper",
                    title: "输出包含二进制内容，无法直接预览",
                    detail: tail.totalBytes > 0 ? "输出大小：\(Self.formatBytes(tail.totalBytes))" : nil
                )

            case let .loaded(tail) where tail.missing == true:
                emptyOutputNotice(
                    icon: "doc.questionmark",
                    title: "输出文件尚未生成或已清理",
                    detail: nil
                )

            case let .loaded(tail):
                logScrollPane(text: tail.text)

            case .idle:
                emptyOutputNotice(
                    icon: "terminal",
                    title: isLoading ? "正在读取输出…" : "暂无输出",
                    detail: nil
                )
            }
        }
    }

    private func logScrollPane(text: String) -> some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(text.isEmpty ? (isLoading ? "正在读取输出…" : "暂无输出") : text)
                            .font(.caption2.monospaced())
                            .foregroundStyle(text.isEmpty ? palette.textMuted : palette.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchorID)
                    }
                }
                .defaultScrollAnchor(.bottom)
                .onScrollPhaseChange { _, newPhase in
                    isUserScrolling = (newPhase == .interacting || newPhase == .decelerating)
                }
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let distanceFromBottom = geo.contentSize.height - geo.visibleRect.maxY
                    return distanceFromBottom <= 28
                } action: { _, nearBottom in
                    if nearBottom {
                        if !isFollowingBottom {
                            isFollowingBottom = true
                        }
                    } else if isUserScrolling && isFollowingBottom {
                        // Only user-initiated upward scroll pauses auto-follow; content growth
                        // during 2s polling or initial layout never detaches follow mode.
                        isFollowingBottom = false
                    }
                }
                .onChange(of: text) { _, _ in
                    guard isFollowingBottom else { return }
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }

                if !isFollowingBottom && !text.isEmpty {
                    Button {
                        HCHaptics.selection()
                        isFollowingBottom = true
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                        }
                    } label: {
                        Label("跟底", systemImage: "arrow.down.to.line")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .hcLiquidGlass(in: Capsule(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                    .accessibilityLabel("恢复自动跟底")
                }
            }
            .frame(minHeight: 180, maxHeight: 380)
            .hcPaperCard(cornerRadius: 14)
        }
    }

    private func emptyOutputNotice(icon: String, title: String, detail: String?) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(palette.textMuted)
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
        .hcPaperCard(cornerRadius: 14)
    }

    private func triggerManualFetch(isRunning: Bool) {
        let wasStopped = shouldStopPolling
        manualFetchTask?.cancel()
        manualFetchTask = Task { @MainActor in
            await fetchOutputOnce()
            if wasStopped && !shouldStopPolling && isRunning {
                pollRestartToken &+= 1
            }
        }
    }

    private func fetchOutputOnce() async {
        guard let account = scene.accountSession, !account.isClosed else { return }
        requestCounter &+= 1
        let myRequest = requestCounter
        isLoading = true
        defer {
            if requestCounter == myRequest {
                isLoading = false
            }
        }
        let result = await account.fetchBackgroundTaskOutput(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            taskId: taskId
        )
        guard !Task.isCancelled, requestCounter == myRequest else { return }
        switch result {
        case let .available(tail):
            transientPollError = nil
            outputState = .loaded(tail)
        case .unavailableInEnvironment:
            transientPollError = nil
            outputState = .unavailableInEnvironment
        case .cancelled:
            break
        case let .failed(message):
            if case .loaded = outputState {
                transientPollError = message
            } else {
                outputState = .failed(message)
            }
        }
    }

    private func markCopied(isLog: Bool) {
        if isLog {
            copiedLog = true
        } else {
            copiedCommand = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1500))
            } catch {
                return
            }
            copiedCommand = false
            copiedLog = false
        }
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    private static func formatCount(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000.0) }
        if count >= 1_000 { return String(format: "%.1fk", Double(count) / 1_000.0) }
        return "\(count)"
    }
}
