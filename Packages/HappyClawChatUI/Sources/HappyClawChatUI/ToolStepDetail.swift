import SwiftUI
import HappyClawKit
import HappyClawDesignSystem
import HappyClawFeatureSupport

public struct ToolStepDetail: View {
    @Environment(\.dismiss) private var dismiss
    public let step: StreamingStep

    public init(step: StreamingStep) {
        self.step = step
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    section("状态", text: outcomeLabel)
                    section("结果摘要", text: step.resultFacts?.formattedSummary)
                    section("输入", text: step.toolInput ?? step.summary)
                    section("完整文本", text: step.text)
                    section("输出预览", text: step.resultPreview)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .textSelection(.enabled)
            .navigationTitle(HCToolActivityDescriber.toolDisplayTitle(for: step.toolName) ?? step.toolName ?? step.title ?? "步骤详情")
            .toolbar {
                HCSheetClose(doneOnMac: true) { dismiss() }
                ToolbarItem(placement: .primaryAction) {
                    Button("复制详情") {
                        HCClipboard.copy([step.toolInput ?? step.summary, step.text, step.resultPreview].compactMap { $0 }.joined(separator: "\n\n"))
                    }.frame(minHeight: 44)
                }
            }
        }
    }
    private var outcomeLabel: String? {
        switch step.outcome {
        case .stopped: return "已停止"
        case .denied: return "权限被拒绝"
        case .unknown, nil: return nil
        }
    }

    @ViewBuilder private func section(_ title: String, text: String?) -> some View {
        if let text, !text.isEmpty {
            VStack(alignment: .leading) {
                Text(title).font(.headline)
                Text(text).font(.body.monospaced())
            }
        }
    }
}
