import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct WorkspaceIconPickerSheet: View {
    let workspace: WorkspaceGroup
    let account: AccountSession
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""

    private var currentIcon: String? {
        if let icon = workspace.iconEmoji { return icon }
        return workspace.iconEmojiKnown == true ? nil : account.workspaceSidebarPrefs.customIcon(for: workspace.jid)
    }

    private static let presets = [
        "💻", "🚀", "🔧", "🧠", "📁", "✨", "📚", "🌐", "🛡️", "🐛",
        "🧪", "🎨", "📝", "🧩", "📊", "🎯", "🌱", "💬", "⚡️", "⭐️"
    ]

    private var customEmoji: String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf16.count <= 16, text.count == 1, let character = text.first,
              HCAccountAvatarContent.isPictographic(character) else { return nil }
        return text
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))]) {
                        ForEach(Self.presets, id: \.self) { emoji in
                            Button { select(emoji) } label: {
                                Text(emoji)
                                    .hcFont(.title)
                                    .frame(width: 44, height: 44)
                                    .background(.tint.opacity(currentIcon == emoji ? 0.15 : 0),
                                                in: RoundedRectangle(cornerRadius: 10))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text(workspace.name)
                }
                Section("自定义图标") {
                    if let currentIcon, !Self.presets.contains(currentIcon) {
                        LabeledContent("当前图标", value: currentIcon).hcFont(.body)
                    }
                    HStack {
                        TextField("输入一个表情符号", text: $input)
                            .onSubmit { if let customEmoji { select(customEmoji) } }
                        Button("使用") { if let customEmoji { select(customEmoji) } }
                            .buttonStyle(.borderless)
                            .disabled(customEmoji == nil)
                    }
                }
                Section {
                    Button("恢复自动图标", systemImage: "arrow.counterclockwise") { select(nil) }
                }
            }
            .disabled(workspace.readOnly == true)
            .formStyle(.grouped)
            .navigationTitle("设置图标")
            .toolbar { HCSheetClose { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }

    private func select(_ emoji: String?) {
        HCHaptics.selection()
        account.taskScope.spawn {
            await account.updateWorkspaceIcon(jid: workspace.jid, iconEmoji: emoji)
        }
        dismiss()
    }
}
