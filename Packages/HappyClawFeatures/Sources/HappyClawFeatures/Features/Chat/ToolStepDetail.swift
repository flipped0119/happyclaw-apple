import SwiftUI
import HappyClawKit
import HappyClawDesignSystem

struct ToolStepDetail: View {
    @Environment(\.dismiss) private var dismiss
    let step: StreamingStep
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    section("输入", text: step.toolInput ?? step.summary)
                    section("完整文本", text: step.text)
                    section("输出预览", text: step.resultPreview)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .textSelection(.enabled)
            .navigationTitle(step.toolName ?? step.title ?? "步骤详情")
            .toolbar {
                HCSheetClose { dismiss() }
                ToolbarItem(placement: .primaryAction) {
                    Button("复制详情") {
                        HCClipboard.copy([step.toolInput ?? step.summary, step.text, step.resultPreview].compactMap { $0 }.joined(separator: "\n\n"))
                    }.frame(minHeight: 44)
                }
            }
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
