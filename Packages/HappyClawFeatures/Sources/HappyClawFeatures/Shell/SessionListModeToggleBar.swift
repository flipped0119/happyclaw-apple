import SwiftUI
import HappyClawDesignSystem

struct SessionListModeToggleBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let grouped: Bool
    let palette: HappyClawPalette
    var leadingInset: CGFloat = 12
    let onSelect: (Bool) -> Void

    var body: some View {
        HStack(spacing: 14) {
            mode("最近对话", directory: false)
            mode("按工作区", directory: true)
            Spacer(minLength: 0)
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, 4)
    }

    private func mode(_ title: LocalizedStringKey, directory: Bool) -> some View {
        let selected = grouped == directory
        return Button {
            guard !selected else { return }
            HCHaptics.selection()
            onSelect(directory)
        } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                .foregroundStyle(selected ? palette.textPrimary : palette.textSecondary)
                .frame(minHeight: 44)
                .overlay(alignment: .bottom) {
                    if selected {
                        Capsule().fill(palette.accent).frame(width: 22, height: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(directory ? "chat-list-mode-workspace" : "chat-list-mode-recent")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
