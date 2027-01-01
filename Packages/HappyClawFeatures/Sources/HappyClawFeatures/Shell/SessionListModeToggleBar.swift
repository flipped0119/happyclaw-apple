import SwiftUI
import HappyClawDesignSystem

struct SessionListModeToggleBar: View {
    let grouped: Bool
    let palette: HappyClawPalette
    var leadingInset: CGFloat = 12
    let onSelect: (Bool) -> Void

    private var selection: Binding<Bool> {
        Binding(
            get: { grouped },
            set: { next in
                guard next != grouped else { return }
                HCHaptics.selection()
                onSelect(next)
            }
        )
    }

    var body: some View {
        Picker("对话列表分组方式", selection: selection) {
            Text("最近对话")
                .tag(false)
                .accessibilityIdentifier("chat-list-mode-recent")
            Text("按工作区")
                .tag(true)
                .accessibilityIdentifier("chat-list-mode-workspace")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .padding(.leading, leadingInset)
        .padding(.trailing, leadingInset)
        .padding(.vertical, 4)
        .accessibilityIdentifier("chat-list-mode-picker")
    }
}
