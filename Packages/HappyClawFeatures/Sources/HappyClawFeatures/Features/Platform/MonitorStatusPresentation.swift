import Foundation
import HappyClawKit
import HappyClawDesignSystem

struct MonitorSessionRouteTarget: Sendable, Equatable, Hashable {
    let workspaceJid: String
    let sessionId: String
}

struct MonitorActiveLoadSummary: Sendable, Equatable {
    let activeTotal: Int
    let activeHostProcesses: Int
    let activeContainers: Int
    let maxConcurrentContainers: Int?
    let showsContainerQuota: Bool

    var containerUtilization: Double? {
        guard showsContainerQuota, let limit = maxConcurrentContainers, limit > 0 else { return nil }
        return min(1, Double(activeContainers) / Double(limit))
    }

    init(status: MonitorSystemStatus, activeRows: [MonitorRunningSessionRow]) {
        if let hosts = status.activeHostProcesses {
            activeHostProcesses = max(0, hosts)
            activeContainers = max(0, status.activeContainers)
            let sum = activeHostProcesses.addingReportingOverflow(activeContainers)
            activeTotal = status.activeTotal ?? (sum.overflow ? Int.max : sum.partialValue)
        } else {
            // 非管理员的 activeContainers 包括宿主机进程，不能再加一次宿主机数。
            activeHostProcesses = activeRows.filter { $0.executionMode == .host }.count
            activeContainers = activeRows.isEmpty ? max(0, status.activeContainers)
                : activeRows.filter { $0.executionMode == .container }.count
            activeTotal = status.activeTotal ?? max(status.activeSessions, status.activeContainers, activeRows.count)
        }
        maxConcurrentContainers = status.maxConcurrentContainers
        showsContainerQuota = status.adminHostOnlyMode != true && (status.maxConcurrentContainers ?? 0) > 0
    }
}

struct MonitorQueuePreviewItem: Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let detail: String
    let routeTarget: MonitorSessionRouteTarget?
}

struct MonitorQueueSummary: Sendable, Equatable {
    let queueLength: Int
    let pendingSessionCount: Int
    let summaryLabel: String
    let previewItems: [MonitorQueuePreviewItem]
    var overflowCount: Int { pendingSessionCount - previewItems.count }

    init(length: Int, rows: [MonitorRunningSessionRow]) {
        let pending = rows.filter(\.hasPendingWork)
        queueLength = length
        pendingSessionCount = pending.count
        var labels: [String] = []
        if length > 0 { labels.append("\(length) 个排队中") }
        if !pending.isEmpty { labels.append("\(pending.count) 个会话有待处理内容") }
        summaryLabel = labels.isEmpty ? "暂无排队" : labels.joined(separator: " · ")
        previewItems = pending.prefix(3).map { row in
            MonitorQueuePreviewItem(
                id: row.id, title: row.primaryTitle,
                detail: [row.secondaryTitle, row.queueDetail].filter { !$0.isEmpty }.joined(separator: " · "),
                routeTarget: row.routeTarget
            )
        }
    }
}

struct MonitorRunningSessionRow: Sendable, Equatable, Identifiable {
    var id: String { jid }
    let jid: String
    let primaryTitle: String
    let secondaryTitle: String
    let executionMode: MonitorExecutionMode
    var executionModeLabel: String {
        switch executionMode {
        case .host: "宿主机"
        case .container: "容器"
        case .unknown: "未知模式"
        }
    }
    var executionModeTone: HCStatusTone { executionMode == .host ? .accent : .neutral }
    var statusLabel: String { isActive ? "运行中" : hasPendingWork ? "排队中" : "空闲" }
    var statusTone: HCStatusTone { isActive ? .success : hasPendingWork ? .warning : .neutral }
    let isActive: Bool
    let hasPendingWork: Bool
    let queueDetail: String
    let ownerUsername: String?
    let processLabel: String?
    let providerName: String?
    let routeTarget: MonitorSessionRouteTarget?

    fileprivate var sortKey: (Int, String, String, String) {
        (isActive ? 0 : hasPendingWork ? 1 : 2, primaryTitle, secondaryTitle, jid)
    }

    init(group: MonitorGroupStatus, defaults: [String: String]) {
        func clean(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }

        jid = group.jid
        let address = SessionAddress.split(group.jid)
        if let workspace = clean(address.workspaceJid),
           let session = clean(group.sessionId) ?? clean(address.sessionId) ?? clean(defaults[workspace]) {
            routeTarget = .init(workspaceJid: workspace, sessionId: session)
        } else {
            routeTarget = nil
        }

        let titles = [group.sessionName, group.workspaceName, group.workspaceFolder, group.groupFolder,
                      group.displayName, group.containerName, group.jid].compactMap(clean)
        let primary = titles.first ?? group.jid
        primaryTitle = primary
        secondaryTitle = titles.first { $0 != primary } ?? ""
        ownerUsername = clean(group.ownerUsername)
        processLabel = clean(group.containerName) ?? clean(group.displayName)
        providerName = clean(group.selectedProviderName) ?? clean(group.selectedProviderId)

        if group.executionMode != nil {
            executionMode = group.parsedExecutionMode
        } else {
            let host = [group.containerName, group.displayName].contains { clean($0)?.hasPrefix("host-") == true }
            executionMode = host ? .host : .container
        }
        isActive = group.active
        hasPendingWork = group.hasPendingWork
        var details: [String] = []
        if group.pendingMessages { details.append("有待处理消息") }
        if group.pendingTasks > 0 { details.append("\(group.pendingTasks) 个待处理任务") }
        queueDetail = details.joined(separator: " · ")
    }
}

struct MonitorStatusPresentation: Sendable, Equatable {
    let activeLoad: MonitorActiveLoadSummary
    let queue: MonitorQueueSummary
    let rows: [MonitorRunningSessionRow]
    let runningCount: Int

    static func make(
        from status: MonitorSystemStatus,
        defaultSessionIdByWorkspace: [String: String] = [:]
    ) -> MonitorStatusPresentation {
        let rows = status.groups.map {
            MonitorRunningSessionRow(group: $0, defaults: defaultSessionIdByWorkspace)
        }.sorted { $0.sortKey < $1.sortKey }
        let active = rows.filter(\.isActive)
        return .init(
            activeLoad: .init(status: status, activeRows: active),
            queue: .init(length: status.queueLength, rows: rows),
            rows: rows, runningCount: active.count
        )
    }
}
