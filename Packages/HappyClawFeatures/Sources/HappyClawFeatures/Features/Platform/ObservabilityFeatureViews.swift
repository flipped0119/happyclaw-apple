import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawDiagnostics
import HappyClawKit
import HappyClawFeatureSupport

struct UsageBillingFeatureView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @State private var model = UsageSummaryScreenModel()

    var body: some View {
        let account = scene.accountSession
        let matchesAccount = account?.isClosed == false && model.accountID == account?.id
        List {
            if matchesAccount, let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                OpenInWebButton(title: "用量明细与筛选", route: .usage, systemImage: "chart.bar.doc.horizontal")
                OpenInWebButton(title: "套餐、充值与兑换", route: .billing, systemImage: "creditcard")
            }

            if matchesAccount, let usage = model.summary {
                Section("用量总览") {
                    LabeledContent("总 Token 消耗", value: formattedNumber(usage.totalTokens))
                    LabeledContent("累计请求", value: "\(usage.totalRequests) 次")
                    if let rate = usage.cacheHitRate {
                        LabeledContent("缓存命中率", value: "\(Int(rate * 100))%")
                    }
                    if let cost = usage.estimatedCostUSD {
                        LabeledContent("估算费用", value: String(format: "$%.2f", cost))
                    }
                }

                if !usage.byModel.isEmpty {
                    let maxTotal = max(1, usage.byModel.map(\.totalTokens).max() ?? 1)
                    Section("分模型用量分布") {
                        ForEach(usage.byModel) { stat in
                            usageRow(title: stat.model, input: stat.inputTokens, output: stat.outputTokens,
                                     cost: stat.costUSD, maxTotal: maxTotal)
                        }
                    }
                }
                if !usage.bySource.isEmpty {
                    let maxTotal = max(1, usage.bySource.map(\.totalTokens).max() ?? 1)
                    Section("分来源用量分布") {
                        ForEach(usage.bySource) { stat in
                            usageRow(
                                title: MemoryAutoDreamBannerPresentation.usageSourceDisplayName(stat.source),
                                input: stat.inputTokens, output: stat.outputTokens,
                                cost: stat.costUSD, maxTotal: maxTotal
                            )
                        }
                    }
                }
            } else if matchesAccount && model.isLoading {
                ProgressView("正在加载用量…")
            } else {
                ContentUnavailableView(
                    "暂无用量统计",
                    systemImage: "chart.bar.xaxis",
                    description: Text("连接服务器并产生对话后将自动汇总 Token 用量与成本。")
                )
                .listRowBackground(Color.clear)
            }
        }
        .hcGroupedListStyle()
        .navigationTitle("用量与计费")
        .task(id: account?.id) { await model.load(for: account) }
        .refreshable { await model.load(for: account, force: true) }
    }

    private func usageRow(title: String, input: Int, output: Int, cost: Double?, maxTotal: Int) -> some View {
        let total = input + output
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .hcFont(.meta, weight: .semibold)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(formattedNumber(total))
                    .hcFont(.caption, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
            }
            ProgressView(value: Double(total) / Double(maxTotal))
                .tint(palette.accent)
            HStack {
                Text("输入 \(formattedNumber(input)) · 输出 \(formattedNumber(output))")
                Spacer()
                if let cost {
                    Text(String(format: "$%.2f", cost))
                }
            }
            .hcFont(.micro)
            .foregroundStyle(palette.textSecondary)
        }
        .padding(.vertical, 3)
    }

    private func formattedNumber(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

struct MonitorFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @State private var model = LocalDiagnosticsScreenModel()
    @State private var server = MonitorStatusScreenModel()

    var body: some View {
        List {
            if let account = scene.accountSession, !account.isClosed, account.id == server.accountID {
                MonitorServerStatusSections(
                    model: server,
                    defaultSessionIdByWorkspace: MonitorStatusPresentation.defaultSessionIdByWorkspace(
                        sessionsByWorkspace: store.sessionsByWorkspace,
                        liveOnlySessionIdsByWorkspace: store.sessionPaging.liveOnlySessionIds,
                        isServerListConfirmedComplete: {
                            SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: $0)
                        }
                    )
                )
            }
            Section {
                OpenInWebButton(title: "在网页中查看服务器状态", route: .monitor, systemImage: "server.rack")
            }

            Section("连接诊断") {
                LabeledContent("服务端地址", value: store.serverURLString.isEmpty ? "未配置" : store.serverURLString)
                LabeledContent("当前网络", value: HCNetworkPathMonitor.shared.interfaceDescription)
                LabeledContent("WebSocket 通道") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.warning)
                            .frame(width: 7, height: 7)
                        Text(store.wsConnected ? "已连接" : "重连中")
                    }
                }
                LabeledContent("服务端地址", value: store.serverURLString.isEmpty ? "未连接" : store.serverURLString)
            }

            Section {
                LabeledContent("已记录崩溃报告", value: "\(model.crashReports.count) 份")
                if let latestCrash = model.crashReports.first {
                    DisclosureGroup {
                        Text(latestCrash.detail)
                            .font(.caption2.monospaced())
                            .foregroundStyle(palette.textSecondary)
                            .textSelection(.enabled)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(latestCrash.summary)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.danger)
                                .lineLimit(2)
                            Text("\(latestCrash.source) · \(latestCrash.appVersion)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let exportedBundleURL = model.exportedBundleURL {
                    ShareLink(item: exportedBundleURL) {
                        Label("分享 / 导出完整脱敏诊断包 (.txt)", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        Task { await model.prepareExport(for: scene) }
                    } label: {
                        Label("重新生成最新诊断包", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isPreparingBundle)
                } else {
                    Button {
                        HCHaptics.light()
                        Task { await model.prepareExport(for: scene) }
                    } label: {
                        HStack(spacing: 8) {
                            if model.isPreparingBundle {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "doc.zipper")
                            }
                            Text(model.isPreparingBundle ? "正在后台生成诊断包…" : "生成脱敏诊断与崩溃日志包")
                        }
                    }
                    .disabled(model.isPreparingBundle)
                }

                Button {
                    HCHaptics.medium()
                    Task { await model.uploadToWorkspace(in: scene) }
                } label: {
                    HStack(spacing: 8) {
                        if model.isUploadingBundle {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "icloud.and.arrow.up")
                        }
                        Text(model.isUploadingBundle ? "正在上传至当前工作区…" : "上传诊断包至当前工作区")
                    }
                }
                .disabled(model.isUploadingBundle || scene.selectedWorkspaceJid == nil)

                if scene.environment.preferences.isCloudSyncAvailable && scene.accountSession?.isEphemeral == false {
                    Button {
                        HCHaptics.light()
                        Task { await model.syncCloudSummary(for: scene) }
                    } label: {
                        HStack(spacing: 8) {
                            if model.isSyncingCloud {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath.icloud")
                            }
                            Text(model.isSyncingCloud ? "正在同步至 iCloud…" : "同步崩溃摘要至 iCloud")
                        }
                    }
                    .disabled(model.isSyncingCloud)

                    if let cloudSummary = model.cloudSummary, !cloudSummary.isEmpty {
                        DisclosureGroup("查看 iCloud 跨设备诊断摘要") {
                            Text(cloudSummary)
                                .font(.caption2.monospaced())
                                .foregroundStyle(palette.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                if !model.crashReports.isEmpty {
                    Button("清空本地崩溃记录", role: .destructive) {
                        model.clearCrashReports()
                        HCHaptics.light()
                    }
                }
            } header: {
                Text("崩溃日志与诊断包")
            } footer: {
                Text("自动通过 MetricKit 与异常捕获收集崩溃堆栈并持久化脱敏运行日志（已自动剔除 Token、Cookie 与 API Key），支持一键分享或上传排查。")
            }

            HangReportsSection(model: model)

            Section {
                if model.diagnostics.isEmpty {
                    Text("暂无最近网络或连接事件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.diagnostics.prefix(40)) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(diagnosticColor(for: entry.level))
                                    .frame(width: 7, height: 7)
                                Text(entry.title)
                                    .font(.caption.weight(.semibold).monospaced())
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if let code = entry.statusCode {
                                    Text("\(code)")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(code >= 400 ? palette.danger : palette.success)
                                }
                                if let ms = entry.durationMs {
                                    Text("\(ms)ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let detail = entry.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                HStack {
                    Text("最近请求与连接日志（\(model.diagnostics.count)）")
                    Spacer()
                    if !model.diagnostics.isEmpty {
                        Button("复制") {
                            HCClipboard.copy(model.formattedDiagnostics())
                            HCHaptics.success()
                            store.showToast("已复制脱敏诊断日志")
                        }
                        .font(.caption2.weight(.semibold))
                        Button("清空", role: .destructive) {
                            model.clearDiagnostics()
                            HCHaptics.light()
                        }
                        .font(.caption2.weight(.semibold))
                    }
                }
                .textCase(nil)
            }
        }
        .hcGroupedListStyle()
        .hcListDensity()
        .navigationTitle("系统监控与诊断")
        .task(id: scene.accountSession?.id) {
            guard !Task.isCancelled else { return }
            model.resetScreen()
            let account = scene.accountSession
            await model.reload(cloud: model.cloudSummaryStore(for: scene))
            await server.load(for: account)
        }
        .refreshable {
            let account = scene.accountSession
            await model.reload(cloud: model.cloudSummaryStore(for: scene))
            guard scene.accountSession?.id == account?.id else { return }
            await server.load(for: account, force: true)
        }
        .onDisappear { model.resetScreen() }
    }

    private func diagnosticColor(for level: HCDiagnosticEvent.Level) -> Color {
        switch level {
        case .info: return palette.success
        case .warning: return palette.warning
        case .error: return palette.danger
        }
    }
}
