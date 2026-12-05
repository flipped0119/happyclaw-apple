import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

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
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .navigationTitle("系统监控")
        .task { await store.loadObservabilityIfNeeded() }
        .refreshable { await store.loadObservabilityIfNeeded(force: true) }
    }
}
