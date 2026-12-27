import SwiftUI
import HappyClawKit
import HappyClawDesignSystem
import HappyClawDesignTokens

struct MonitorServerStatusSections: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let model: MonitorStatusScreenModel
    let defaultSessionIdByWorkspace: [String: String]

    var body: some View {
        if let error = model.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle")
                .hcFont(.caption)
                .foregroundStyle(palette.warning)
        }
        if let status = model.status {
            let presentation = MonitorStatusPresentation.make(
                from: status, defaultSessionIdByWorkspace: defaultSessionIdByWorkspace
            )
            overview(status, load: presentation.activeLoad)
            queueSection(presentation.queue)
            sessionsSection(presentation)
        } else if model.isLoading {
            ProgressView("正在加载服务器状态…")
        }
    }

    private func overview(_ status: MonitorSystemStatus, load: MonitorActiveLoadSummary) -> some View {
        Section("服务器概览") {
            LabeledContent("活跃负载", value: "共 \(load.activeTotal)")
            HStack {
                Label("宿主机 \(load.activeHostProcesses)", systemImage: "desktopcomputer")
                Spacer()
                Label("容器 \(load.activeContainers)", systemImage: "shippingbox")
            }
            .hcFont(.meta, weight: .semibold)
            .foregroundStyle(palette.textPrimary)
            if let utilization = load.containerUtilization, let limit = load.maxConcurrentContainers {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("容器配额", value: "\(load.activeContainers) / \(limit)")
                        .hcFont(.caption)
                    ProgressView(value: utilization).tint(palette.accent)
                }
            }
            LabeledContent("服务状态") {
                HCStatusBadge(status.healthy ? "正常" : "异常", tone: status.healthy ? .success : .danger)
                    .fixedSize()
            }
            LabeledContent("运行时间", value: status.uptimeDisplay)
            LabeledContent("版本", value: status.version)
        }
    }

    private func queueSection(_ queue: MonitorQueueSummary) -> some View {
        Section("等待队列") {
            Text(queue.summaryLabel).hcFont(.meta, weight: .semibold)
            ForEach(queue.previewItems) { item in
                sessionLink(item.routeTarget) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title)
                            .hcFont(.meta)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(item.detail)
                            .hcFont(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
            }
            if queue.overflowCount > 0 {
                Text("另有 \(queue.overflowCount) 个会话待处理")
                    .hcFont(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
        }
    }

    private func sessionsSection(_ presentation: MonitorStatusPresentation) -> some View {
        Section {
            if presentation.rows.isEmpty {
                Text("暂无会话").foregroundStyle(palette.textSecondary)
            }
            ForEach(presentation.rows) { row in
                sessionLink(row.routeTarget) {
                    MonitorSessionLabel(row: row)
                }
            }
        } header: {
            HStack {
                Text("运行会话")
                Spacer()
                HCStatusBadge("\(presentation.runningCount) 运行中 / 共 \(presentation.rows.count)", tone: .accent)
                    .fixedSize()
            }
            .textCase(nil)
        }
    }

    @ViewBuilder
    private func sessionLink<Content: View>(
        _ target: MonitorSessionRouteTarget?, @ViewBuilder content: () -> Content
    ) -> some View {
        if let target {
            Button {
                HCHaptics.light()
                Task {
                    await scene.selectSession(
                        workspaceJid: target.workspaceJid, sessionId: target.sessionId, switchToChat: true
                    )
                }
            } label: {
                HStack {
                    content()
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .hcFont(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            content()
        }
    }
}

private struct MonitorSessionLabel: View {
    @Environment(\.hcPalette) private var palette
    let row: MonitorRunningSessionRow

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(row.primaryTitle)
                .hcFont(.meta, weight: .semibold)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            if !row.secondaryTitle.isEmpty {
                Text(row.secondaryTitle)
                    .hcFont(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            HStack(spacing: 6) {
                HCStatusBadge(row.executionModeLabel, tone: row.executionModeTone).fixedSize()
                HCStatusBadge(row.statusLabel, tone: row.statusTone, showDot: true).fixedSize()
            }
            if row.hasPendingWork {
                Text(row.queueDetail).hcFont(.caption).foregroundStyle(palette.warning)
            }
            let metadata = [row.ownerUsername, row.providerName, row.processLabel]
                .compactMap { $0 }.filter { $0 != row.primaryTitle && $0 != row.secondaryTitle }
            if !metadata.isEmpty {
                Text(metadata.joined(separator: " · "))
                    .hcFont(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 4)
    }
}
