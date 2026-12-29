import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// Chips for large pastes held outside the text view (RFC-0003 F4.3). Tap to preview, × to remove.
public struct ComposerPastedTextStrip: View {
    public let blocks: [HCPastedTextBlock]
    public let onRemove: (UUID) -> Void
    public let onExpandToComposer: ((HCPastedTextBlock) -> Void)?

    @Environment(\.hcPalette) private var palette
    @State private var previewing: HCPastedTextBlock?

    public init(
        blocks: [HCPastedTextBlock],
        onRemove: @escaping (UUID) -> Void,
        onExpandToComposer: ((HCPastedTextBlock) -> Void)? = nil
    ) {
        self.blocks = blocks
        self.onRemove = onRemove
        self.onExpandToComposer = onExpandToComposer
    }

    public var body: some View {
        if !blocks.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(blocks) { block in chip(block) }
                }
                .padding(.horizontal, HCComposerMetrics.contentInset)
                .padding(.top, 10)
            }
            .scrollIndicators(.hidden)
            .sheet(item: $previewing) { block in
                PastedTextPreview(block: block, onRemove: onRemove, onExpandToComposer: onExpandToComposer)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private func chip(_ block: HCPastedTextBlock) -> some View {
        HStack(spacing: 6) {
            Button { previewing = block } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.plaintext")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(block.preview.isEmpty ? "粘贴的文本" : block.preview)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Text(block.statsSummary)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("粘贴的文本，\(block.lineCount) 行，点按预览")

            Button { onRemove(block.id) } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(palette.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除粘贴的文本")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 240, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surface))
    }
}

private struct PastedTextPreview: View {
    let block: HCPastedTextBlock
    let onRemove: (UUID) -> Void
    let onExpandToComposer: ((HCPastedTextBlock) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.hcPalette) private var palette

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(block.lineCount) 行 · \(block.characterCount) 字符")
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .padding()
                Divider()
                ScrollView {
                    Text(verbatim: block.text)
                        .font(.body.monospaced())
                        .foregroundStyle(palette.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                Divider()
                HStack {
                    Button("删除", role: .destructive) {
                        HCHaptics.light()
                        dismiss()
                        onRemove(block.id)
                    }
                    Spacer()
                    if let onExpandToComposer {
                        Button("展开到输入框") {
                            HCHaptics.light()
                            dismiss()
                            onExpandToComposer(block)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
            }
            .background(palette.surface)
            .navigationTitle("粘贴的文本")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
