import SwiftUI
import HappyClawDesignSystem
import HappyClawDiagnostics

/// "主线程卡顿" in 系统监控与诊断: what the hang watchdog and MetricKit recorded on this device,
/// and a share action for the plain-text report (stacks included). Nothing is sent anywhere
/// unless the user shares the file.
struct HangReportsSection: View {
    let model: LocalDiagnosticsScreenModel
    @Environment(\.hcPalette) private var palette

    var body: some View {
        Section {
            LabeledContent("本次启动", value: "\(model.sessionHangTotals.count) 次 · 共 \(model.sessionHangTotals.totalMs)ms")
            LabeledContent("已保存报告", value: "\(model.performanceReports.count) 份")
            ForEach(model.performanceReports.prefix(20)) { report in
                DisclosureGroup {
                    Text(report.formatted)
                        .font(.caption2.monospaced())
                        .foregroundStyle(palette.textSecondary)
                        .textSelection(.enabled)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(report.summary)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle((report.durationMs ?? 0) >= 1_000 ? palette.danger : palette.warning)
                            .lineLimit(2)
                        Text("\(report.capturedAt.formatted(date: .abbreviated, time: .standard)) · \(report.appVersion)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let url = model.hangReportURL {
                ShareLink(item: url) {
                    Label("分享 / 导出卡顿报告 (.txt)", systemImage: "square.and.arrow.up")
                }
            }
            Button {
                HCHaptics.light()
                Task { await model.prepareHangReport(appVersion: HCPerformanceReport.appVersionDescription) }
            } label: {
                HStack(spacing: 8) {
                    if model.isPreparingHangReport {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "gauge.with.dots.needle.33percent")
                    }
                    Text(model.hangReportURL == nil ? "生成卡顿报告" : "重新生成卡顿报告")
                }
            }
            .disabled(model.isPreparingHangReport)
            .accessibilityIdentifier("diagnostics-hang-report")
            if !model.performanceReports.isEmpty {
                Button("清空卡顿记录", role: .destructive) {
                    model.clearPerformanceReports()
                    HCHaptics.light()
                }
            }
        } header: {
            Text("主线程卡顿")
        } footer: {
            Text("主线程超过 250ms 未响应时，本机记录当时进行中的环节、最近事件和主线程调用栈；MetricKit 的卡顿、CPU 与磁盘写入报告也存在这里。报告只保存在本机，分享后才会离开设备。")
        }
    }
}
