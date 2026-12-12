import SwiftUI
import HappyClawDesignSystem

/// What an empty conversation shows: the welcome hero, or, when the history load failed, a
/// failure state with retry (an empty list must not pose as a new conversation).
enum ChatEmptySurface: Equatable {
    case hero
    case loadFailed(String)

    static func resolve(chatError: String?) -> ChatEmptySurface {
        guard let error = chatError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else { return .hero }
        return .loadFailed(error)
    }
}

/// Full-surface failure state for a conversation whose messages could not be loaded.
struct ChatLoadFailedState: View {
    let message: String

    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.bubble")
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(palette.textMuted)
            Text("对话记录没能加载出来")
                .font(.headline)
                .foregroundStyle(palette.textPrimary)
            Text(ChatErrorText.display(message))
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                store.chatError = nil
                Task { await store.reconnectChat() }
            } label: {
                Text("重试").font(.subheadline.weight(.semibold)).frame(minWidth: 96, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
        }
        .padding(.horizontal, 32)
        .padding(.top, 96)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("chat-load-failed")
    }
}
