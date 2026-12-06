import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct UsageBillingFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        List {
            if let billing = store.billingBalance {
                Section("套餐与额度") {
                    LabeledContent("当前方案", value: billing.planName)
                    LabeledContent("余额", value: billing.balanceDisplay)
                    LabeledContent("计费方式", value: billing.autoRenew ? "自动续费" : "按量计费")
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("本周期额度")
                                .font(.subheadline)
                            Spacer()
                            Text("\(Int(billing.quotaUsedRatio * 100))%")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palette.accent)
                        }
                        ProgressView(value: min(1.0, max(0.0, billing.quotaUsedRatio)))
                            .tint(palette.accent)
                    }
                    .padding(.vertical, 2)
                }
            }

            if let usage = store.usageSummary {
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
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(stat.model)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(formattedNumber(stat.totalTokens))
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                ProgressView(value: Double(stat.totalTokens) / Double(maxTotal))
                                    .tint(palette.accent)
                                HStack {
                                    Text("输入 \(formattedNumber(stat.inputTokens)) · 输出 \(formattedNumber(stat.outputTokens))")
                                    Spacer()
                                    if let cost = stat.costUSD {
                                        Text(String(format: "$%.2f", cost))
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "暂无用量统计",
                    systemImage: "chart.bar.xaxis",
                    description: Text("连接服务器并产生对话后将自动汇总 Token 用量与成本。")
                )
                .listRowBackground(Color.clear)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .navigationTitle("用量与计费")
        .task { await store.loadObservabilityIfNeeded() }
        .refreshable { await store.loadObservabilityIfNeeded(force: true) }
    }

    private func formattedNumber(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

struct MonitorFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var diagnostics: [HCDiagnosticEvent] = []
    @State private var crashReports: [HCCrashReportRecord] = []
    @State private var exportedBundleURL: URL?
    @State private var isPreparingBundle = false
    @State private var isUploadingBundle = false
    @State private var isSyncingCloud = false

    var body: some View {
        let status = store.monitorStatus
        let healthy = status?.healthy ?? true

        List {
            Section("运行健康") {
                HStack(spacing: 12) {
                    Image(systemName: healthy ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        .font(.title2)
                        .foregroundStyle(healthy ? palette.success : palette.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(healthy ? "系统运行健康" : "检测到异常指标")
                            .font(.headline)
                        Text("\(status?.version ?? "HappyClaw") · \(status?.uptimeDisplay ?? "在线")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
                LabeledContent("活跃会话", value: "\(status?.activeSessions ?? 0)")
                LabeledContent("运行中容器", value: "\(status?.activeContainers ?? 0)")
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
                LabeledContent("运行模式", value: store.isDemoMode ? "Demo 模拟环境" : "Live 真实服务端")
            }

            Section {
                LabeledContent("已记录崩溃报告", value: "\(crashReports.count) 份")
                if let latestCrash = crashReports.first {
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

                if let exportedBundleURL {
                    ShareLink(item: exportedBundleURL) {
                        Label("分享 / 导出完整脱敏诊断包 (.txt)", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        Task { await prepareExportBundle() }
                    } label: {
                        Label("重新生成最新诊断包", systemImage: "arrow.clockwise")
                    }
                    .disabled(isPreparingBundle)
                } else {
                    Button {
                        HCHaptics.light()
                        Task { await prepareExportBundle() }
                    } label: {
                        HStack(spacing: 8) {
                            if isPreparingBundle {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "doc.zipper")
                            }
                            Text(isPreparingBundle ? "正在后台生成诊断包…" : "生成脱敏诊断与崩溃日志包")
                        }
                    }
                    .disabled(isPreparingBundle)
                }

                Button {
                    HCHaptics.medium()
                    Task {
                        isUploadingBundle = true
                        await store.uploadDiagnosticsBundleToActiveWorkspace()
                        isUploadingBundle = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isUploadingBundle {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "icloud.and.arrow.up")
                        }
                        Text(isUploadingBundle ? "正在上传至当前工作区…" : "上传诊断包至当前工作区")
                    }
                }
                .disabled(isUploadingBundle || store.selectedWorkspaceJid == nil)

                if store.isCloudSyncAvailable {
                    Button {
                        HCHaptics.light()
                        Task {
                            isSyncingCloud = true
                            await store.syncLatestCrashSummaryToCloud()
                            isSyncingCloud = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if isSyncingCloud {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath.icloud")
                            }
                            Text(isSyncingCloud ? "正在同步至 iCloud…" : "同步崩溃摘要至 iCloud")
                        }
                    }
                    .disabled(isSyncingCloud)

                    if let cloudSummary = store.cloudSyncedCrashSummary, !cloudSummary.isEmpty {
                        DisclosureGroup("查看 iCloud 跨设备诊断摘要") {
                            Text(cloudSummary)
                                .font(.caption2.monospaced())
                                .foregroundStyle(palette.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                if !crashReports.isEmpty {
                    Button("清空本地崩溃记录", role: .destructive) {
                        HCCrashDiagnosticsCenter.shared.clearReports()
                        crashReports = []
                        HCHaptics.light()
                    }
                }
            } header: {
                Text("崩溃日志与诊断包")
            } footer: {
                Text("自动通过 MetricKit 与异常捕获收集崩溃堆栈并持久化脱敏运行日志（已自动剔除 Token、Cookie 与 API Key），支持一键分享或上传排查。")
            }

            Section {
                if diagnostics.isEmpty {
                    Text("暂无最近网络或连接事件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(diagnostics.prefix(40)) { entry in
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
                    Text("最近请求与连接日志（\(diagnostics.count)）")
                    Spacer()
                    if !diagnostics.isEmpty {
                        Button("复制") {
                            let report = HCDiagnosticsLog.shared.formattedReport()
                            #if os(iOS)
                            UIPasteboard.general.string = report
                            #elseif os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report, forType: .string)
                            #endif
                            HCHaptics.success()
                            store.showToast("已复制脱敏诊断日志")
                        }
                        .font(.caption2.weight(.semibold))
                        Button("清空", role: .destructive) {
                            HCDiagnosticsLog.shared.clear()
                            diagnostics = []
                            HCHaptics.light()
                        }
                        .font(.caption2.weight(.semibold))
                    }
                }
                .textCase(nil)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .hcListDensity()
        .navigationTitle("系统监控与诊断")
        .task {
            diagnostics = HCDiagnosticsLog.shared.snapshot(limit: 60)
            crashReports = await Task.detached(priority: .utility) {
                HCCrashDiagnosticsCenter.shared.loadReports()
            }.value
            _ = store.loadCloudSyncedCrashSummary()
            await store.loadObservabilityIfNeeded()
            diagnostics = HCDiagnosticsLog.shared.snapshot(limit: 60)
        }
        .refreshable {
            await store.loadObservabilityIfNeeded(force: true)
            diagnostics = HCDiagnosticsLog.shared.snapshot(limit: 60)
            crashReports = await Task.detached(priority: .utility) {
                HCCrashDiagnosticsCenter.shared.loadReports()
            }.value
            _ = store.loadCloudSyncedCrashSummary()
        }
    }

    private func prepareExportBundle() async {
        isPreparingBundle = true
        let host = URL(string: store.serverURLString)?.host
        let url = await Task.detached(priority: .utility) {
            try? HCCrashDiagnosticsCenter.shared.writeExportBundleFile(serverHost: host)
        }.value
        exportedBundleURL = url
        isPreparingBundle = false
        if url == nil {
            store.showToast("生成诊断包失败，请重试")
        }
    }

    private func diagnosticColor(for level: HCDiagnosticEvent.Level) -> Color {
        switch level {
        case .info: return palette.success
        case .warning: return palette.warning
        case .error: return palette.danger
        }
    }
}
