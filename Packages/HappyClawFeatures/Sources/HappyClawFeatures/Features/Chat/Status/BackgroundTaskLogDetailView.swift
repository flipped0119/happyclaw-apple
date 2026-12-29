import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

private extension SessionBackgroundTask {
    var canPollShellOutput: Bool { hasOutputFile || hasLiveOutput }
}

/// A stable SwiftUI task identity. Stream deltas, timestamps and scene changes must
/// never trigger extra trace reads. A running-to-ended change always requests a final read.
struct BackgroundTaskOutputPlan: Equatable {
    enum Mode: Equatable { case idle, once, poll }
    let taskId: String
    let isRunning: Bool
    let hasOutputFile: Bool
    let hasLiveOutput: Bool
    let mode: Mode
    let refreshToken: UInt64

    init(task: SessionBackgroundTask, scenePhase: HCScenePhase, refreshToken: UInt64) {
        taskId = task.id
        isRunning = task.status.isRunning
        hasOutputFile = !task.isSubagentTask && task.hasOutputFile
        hasLiveOutput = !task.isSubagentTask && task.hasLiveOutput
        self.refreshToken = refreshToken
        if task.isSubagentTask {
            mode = .once
        } else if !task.canPollShellOutput {
            mode = .idle
        } else if !isRunning {
            mode = .once
        } else {
            mode = scenePhase == .active ? .poll : .idle
        }
    }
}

/// Shell output follows an active scene. Subagent activity follows the session's stream,
/// with a single retained trace read on entry, completion or explicit refresh.
struct BackgroundTaskLogDetailView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcScenePhase) private var scenePhase

    let workspaceJid: String
    let sessionId: String
    let taskId: String

    @State private var outputState: OutputViewState = .idle
    @State private var transientPollError: String?
    @State private var isLoading = false
    @State private var follow = HCTerminalFollowState()
    @State private var output = HCTerminalOutputSanitizer.sanitize("")
    @State private var lastRawOutputFingerprint: String?
    @State private var wrapLines = true
    @State private var headerHeight: CGFloat?
    @State private var refreshToken: UInt64 = 0
    @State private var requestCounter: UInt64 = 0

    private static let pollInterval: Duration = .seconds(2)

    private enum OutputViewState: Equatable {
        case idle
        case loaded(BackgroundTaskOutputTail)
        case unavailableInEnvironment
        case failed(String)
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
        .hcLargeContentSheetSizing()
        .navigationTitle(task?.resolvedTitle ?? "任务详情")
        #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func detailBody(task: SessionBackgroundTask) -> some View {
        let plan = BackgroundTaskOutputPlan(task: task, scenePhase: scenePhase, refreshToken: refreshToken)
        let activity: HCSubagentActivitySnapshot? = {
            guard task.isSubagentTask, let account = scene.accountSession else { return nil }
            let cell = account.backgroundTasksStore.cell(for: sessionKey)
            return HCSubagentActivityProjection.project(
                task: task,
                liveState: cell.liveSubagentState(for: task.id),
                serverTrace: loadedTail?.subagentTrace,
                fallbackOutputText: loadedTail?.text
            )
        }()

        return Group {
            if let activity {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        header(task: task, activity: activity)
                        BackgroundSubagentActivityView(
                            snapshot: activity,
                            isRunning: task.status.isRunning,
                            isLoading: isLoading,
                            onRefresh: { refreshToken &+= 1 }
                        ) {
                            outputBody(task: task)
                        }
                        if activity.hasContent, case let .failed(message) = outputState {
                            Text(message)
                                .hcFont(.caption)
                                .foregroundStyle(palette.warning)
                        } else if let transientPollError {
                            Text("刷新失败（\(transientPollError)），保留上次记录")
                                .hcFont(.caption)
                                .foregroundStyle(palette.warning)
                        }
                    }
                    .padding(16)
                }
            } else {
                GeometryReader { bounds in
                    VStack(alignment: .leading, spacing: 8) {
                        let limit = max(0, bounds.size.height * 0.52)
                        ScrollView {
                            header(task: task, activity: nil)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: min(headerHeight ?? limit, limit))
                        outputSection(task: task)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                }
                .padding(12)
            }
        }
        .background(palette.canvas)
        .task(id: plan) {
            guard plan.mode != .idle else {
                follow.finishRefresh()
                if !task.isSubagentTask && !task.canPollShellOutput {
                    output = HCTerminalOutputSanitizer.sanitize("")
                    lastRawOutputFingerprint = nil
                    follow = HCTerminalFollowState()
                    outputState = .idle
                }
                return
            }
            await fetchOutputOnce()
            guard plan.mode == .poll, !shouldStopPolling else { return }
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

    private func header(task: SessionBackgroundTask, activity: HCSubagentActivitySnapshot?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            metadataCard(task: task, activity: activity)
            if let command = task.command, !command.isEmpty {
                BackgroundTaskCommandView(command: command)
            }
            if let summary = task.summary, !summary.isEmpty {
                summaryCard(summary: summary)
            }
        }
    }

    private var shouldStopPolling: Bool {
        switch outputState {
        case .unavailableInEnvironment:
            return true
        case let .loaded(tail) where tail.binary == true && !tail.waiting:
            return true
        default:
            return false
        }
    }

    private func metadataCard(task: SessionBackgroundTask, activity: HCSubagentActivitySnapshot?) -> some View {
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
                Text(task.resolvedTitle.isEmpty ? kindLabel : task.resolvedTitle)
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
                if let tool = activity?.lastToolName ?? task.lastToolName, !tool.isEmpty {
                    Text("·")
                        .foregroundStyle(palette.textMuted)
                    Text(tool)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if let type = activity?.subagentType ?? task.subagentType, !type.isEmpty {
                HCStatusBadge(type, tone: .neutral)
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

    private var loadedTail: BackgroundTaskOutputTail? {
        if case let .loaded(tail) = outputState { return tail }
        return nil
    }

    private func outputSection(task: SessionBackgroundTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            BackgroundTaskTerminalToolbar(
                output: output, running: task.status.isRunning, follow: follow,
                canRefresh: task.canPollShellOutput, wrapLines: $wrapLines
            ) {
                HCHaptics.light()
                requestManualRefresh()
            }
            if let tail = loadedTail {
                HStack(spacing: 8) {
                    if tail.liveSource == .sdkControl { Text("SDK 实时流") }
                    if tail.liveSource == .file { Text("宿主机日志") }
                    if tail.truncated {
                        Text(tail.liveSource == .sdkControl ? "仅显示最后 8 KB" : "仅显示最后 64 KB")
                    }
                    if tail.totalBytes > 0 { Text("总大小 \(Self.formatBytes(tail.totalBytes))") }
                }
                .hcFont(.micro)
                .foregroundStyle(palette.textMuted)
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
        if !task.isSubagentTask, task.status.isRunning,
           loadedTail?.waiting == true || (!task.canPollShellOutput && task.supportsLiveShellOutput) {
            emptyOutputNotice(icon: "terminal", title: "等待任务输出…", detail: nil)
        } else if !task.isSubagentTask, !task.status.isRunning, loadedTail?.waiting == true {
            emptyOutputNotice(icon: "terminal", title: "任务已结束，暂无可展示输出", detail: nil)
        } else if !task.isSubagentTask, !task.canPollShellOutput {
            emptyOutputNotice(
                icon: "doc.text",
                title: "该任务未提供输出",
                detail: nil
            )
        } else {
            switch outputState {
            case .unavailableInEnvironment:
                emptyOutputNotice(
                    icon: "lock.shield",
                    title: "当前环境无法读取任务输出",
                    detail: "服务端可能未提供 SDK 实时输出，或当前账号无权读取宿主机日志。"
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
                        requestManualRefresh()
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

            case .loaded where task.isSubagentTask, .idle where task.isSubagentTask:
                let placeholder = task.status.isRunning ? "子代理正在运行，等待工具调用或输出…" : "暂无子代理执行详情"
                emptyOutputNotice(icon: "person", title: isLoading ? "正在读取执行记录…" : placeholder, detail: nil)

            case .loaded:
                BackgroundTaskTerminalPane(text: output.text, wrapLines: wrapLines, follow: $follow)

            case .idle:
                emptyOutputNotice(
                    icon: "terminal",
                    title: isLoading ? "正在读取输出…" : "暂无输出",
                    detail: nil
                )
            }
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

    private func requestManualRefresh() {
        // Invalidate a polling request before restarting the task with its new identity.
        requestCounter &+= 1
        follow.beginRefresh(manual: true)
        refreshToken &+= 1
    }

    private func fetchOutputOnce() async {
        guard !Task.isCancelled else { return }
        guard let account = scene.accountSession, !account.isClosed else {
            follow.finishRefresh()
            return
        }
        requestCounter &+= 1
        let myRequest = requestCounter
        isLoading = true
        defer {
            if requestCounter == myRequest {
                isLoading = false
                follow.finishRefresh()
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
            if task?.isSubagentTask == false {
                let rawText = tail.text
                let previousFingerprint = lastRawOutputFingerprint
                let processed: (fingerprint: String, sanitized: HCTerminalSanitizedOutput?, wasTruncated: Bool) =
                    await OffMainWork.run(priority: .userInitiated) {
                        let maxBytes = HCTerminalOutputPolicy.maxSanitizedInputBytes
                        let wasTruncated = rawText.utf8.count > maxBytes
                        let bounded = String(HCTerminalOutputSanitizer.boundedSuffix(rawText, maxInputBytes: maxBytes))
                        let fingerprint = HCTerminalOutputSanitizer.fingerprint(bounded, maxInputBytes: maxBytes)
                        if fingerprint == previousFingerprint {
                            return (fingerprint, nil as HCTerminalSanitizedOutput?, wasTruncated)
                        }
                        return (fingerprint, HCTerminalOutputSanitizer.sanitize(bounded, maxInputBytes: maxBytes), wasTruncated)
                    }
                guard !Task.isCancelled, requestCounter == myRequest else { return }
                transientPollError = nil
                lastRawOutputFingerprint = processed.fingerprint
                if let sanitized = processed.sanitized {
                    output = sanitized
                    follow.observe(sanitized, at: .now)
                }
                let metadataTail = BackgroundTaskOutputTail(
                    text: "",
                    truncated: tail.truncated || processed.wasTruncated,
                    totalBytes: tail.totalBytes,
                    missing: tail.missing,
                    binary: tail.binary,
                    waiting: tail.waiting,
                    liveSource: tail.liveSource,
                    subagentTrace: nil
                )
                outputState = .loaded(metadataTail)
            } else {
                transientPollError = nil
                outputState = .loaded(tail)
            }
        case .unavailableInEnvironment:
            transientPollError = nil
            output = HCTerminalOutputSanitizer.sanitize("")
            lastRawOutputFingerprint = nil
            follow = HCTerminalFollowState()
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
