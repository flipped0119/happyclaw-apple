import SwiftUI
import HappyClawDesignSystem

/// Chips for large pastes held outside the text view (RFC-0003 F4.3). Tap to preview, × to remove.
public struct ComposerPastedTextStrip: View {
    public let blocks: [HCPastedTextBlock]
    public let onRemove: (UUID) -> Void

    @Environment(\.hcPalette) private var palette
    @State private var previewing: HCPastedTextBlock?

    public init(blocks: [HCPastedTextBlock], onRemove: @escaping (UUID) -> Void) {
        self.blocks = blocks
        self.onRemove = onRemove
    }

    public var body: some View {
        if !blocks.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(blocks) { block in chip(block) }
                }
                .padding(.horizontal, HCComposerMetrics.contentInset)
                .padding(.top, 10)
            }
            .sheet(item: $previewing) { block in
                NavigationStack {
                    ScrollView {
                        Text(block.text)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle("粘贴的文本（\(block.lineCount) 行）")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { previewing = nil }
                        }
                    }
                }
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
                        Text("\(block.lineCount) 行 · \(block.text.count) 字")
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
