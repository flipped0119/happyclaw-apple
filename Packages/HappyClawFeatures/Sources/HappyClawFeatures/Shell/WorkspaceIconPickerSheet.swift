import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct WorkspaceIconPickerSheet: View {
    let workspace: WorkspaceGroup
    let prefs: WorkspaceSidebarPrefsStore
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""

    private static let presets = [
        "💻", "🚀", "🔧", "🧠", "📁", "✨", "📚", "🌐", "🛡️", "🐛",
        "🧪", "🎨", "📝", "🧩", "📊", "🎯", "🌱", "💬", "⚡️", "⭐️"
    ]

    private var customEmoji: String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count == 1, let character = text.first,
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
                                    .background(.tint.opacity(prefs.customIcon(for: workspace.jid) == emoji ? 0.15 : 0),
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
            .formStyle(.grouped)
            .navigationTitle("设置图标")
            .toolbar { HCSheetClose { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }

    private func select(_ emoji: String?) {
        HCHaptics.selection()
        prefs.setCustomIcon(emoji, for: workspace.jid)
        dismiss()
    }
}
