import SwiftUI
import HappyClawChatUI
import HappyClawDesignSystem

/// Full-surface failure state for a conversation whose messages could not be loaded.
struct ChatLoadFailedState: View {
    let message: String

    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        ContentUnavailableView {
            Label("对话记录没能加载出来", systemImage: "exclamationmark.bubble")
        } description: {
            Text(ChatErrorText.display(message))
        } actions: {
            Button {
                store.chatError = nil
                Task { await store.reconnectChat() }
            } label: {
                Text("重试")
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: 96, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
        }
        .padding(.top, 64)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("chat-load-failed")
    }
}
