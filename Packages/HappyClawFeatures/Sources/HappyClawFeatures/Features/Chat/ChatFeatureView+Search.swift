import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure matching & index-remapping policy for in-chat message search so loading older history
/// keeps the active match anchored to its `messageId` instead of drifting by array offset.
enum ChatInChatSearchMatchPolicy {
    static func matchingMessageIds(in messages: [ChatMessage], query: String) -> [String] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return [] }
        return messages.compactMap { msg in
            msg.content.lowercased().contains(normalized) ? msg.id : nil
        }
    }

    static func remappedIndex(
        activeMessageId: String?,
        previousIndex: Int,
        in updatedIds: [String]
    ) -> Int {
        guard !updatedIds.isEmpty else { return 0 }
        if let activeMessageId, let mapped = updatedIds.firstIndex(of: activeMessageId) {
            return mapped
        }
        return min(max(previousIndex, 0), updatedIds.count - 1)
    }
}

private struct ChatSearchMessagesVersion: Equatable {
    let count: Int
    let firstId: String?
    let lastId: String?
}

extension ChatFeatureView {
    func recomputeSearchMatches() -> [String] {
        let ids = ChatInChatSearchMatchPolicy.matchingMessageIds(
            in: scene.activeMessages,
            query: inChatSearchQuery
        )
        cachedSearchMatchIds = ids
        return ids
    }

    func dismissInChatSearchBar() {
        HCHaptics.light()
        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
            isSearchBarVisible = false
            inChatSearchQuery = ""
            cachedSearchMatchIds = []
            activeSearchMatchMessageId = nil
            activeSearchMatchIndex = 0
            isSearchFieldFocused = false
        }
    }

    func inChatSearchBar() -> some View {
        ChatInChatSearchBarView(
            scene: scene,
            horizontalPadding: horizontalPadding,
            isSearchBarVisible: isSearchBarVisible,
            query: inChatSearchQueryBinding,
            cachedMatchIds: cachedSearchMatchIds,
            activeMatchIndex: Binding(
                get: { activeSearchMatchIndex },
                set: { activeSearchMatchIndex = $0 }
            ),
            activeMatchMessageId: $activeSearchMatchMessageId,
            isSearchFieldFocused: $isSearchFieldFocused,
            recomputeMatches: { recomputeSearchMatches() },
            onJump: { requestSearchJump(to: $0) },
            onDismiss: { dismissInChatSearchBar() }
        )
    }
}

/// Concrete non-generic in-chat search bar view so `ChatFeatureView.body` stays shallow in Debug.
private struct ChatInChatSearchBarView: View {
    @Environment(\.hcPalette) private var palette
    let scene: SceneSession
    let horizontalPadding: CGFloat
    let isSearchBarVisible: Bool
    @Binding var query: String
    let cachedMatchIds: [String]
    @Binding var activeMatchIndex: Int
    @Binding var activeMatchMessageId: String?
    var isSearchFieldFocused: FocusState<Bool>.Binding
    let recomputeMatches: () -> [String]
    let onJump: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        let matches = cachedMatchIds
        let total = matches.count
        let clampedIndex = total > 0 ? min(max(activeMatchIndex, 0), total - 1) : 0
        let messagesVersion = ChatSearchMessagesVersion(
            count: scene.activeMessages.count,
            firstId: scene.activeMessages.first?.id,
            lastId: scene.activeMessages.last?.id
        )

        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                TextField("在当前会话中搜索消息…", text: $query)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                    .focused(isSearchFieldFocused)
                    .onKeyPress(.escape) {
                        onDismiss()
                        return .handled
                    }
                    .onAppear {
                        isSearchFieldFocused.wrappedValue = true
                        if !query.isEmpty {
                            let anchoredId = activeMatchMessageId
                                ?? (cachedMatchIds.indices.contains(activeMatchIndex)
                                    ? cachedMatchIds[activeMatchIndex]
                                    : nil)
                            let updated = recomputeMatches()
                            let remapped = ChatInChatSearchMatchPolicy.remappedIndex(
                                activeMessageId: anchoredId,
                                previousIndex: activeMatchIndex,
                                in: updated
                            )
                            activeMatchIndex = remapped
                            activeMatchMessageId = updated.indices.contains(remapped) ? updated[remapped] : nil
                            if let targetId = activeMatchMessageId {
                                onJump(targetId)
                            }
                        }
                    }
                    .onChange(of: scene.sidebarTransientState.inChatSearchFocusTrigger) { _, _ in
                        if isSearchBarVisible {
                            isSearchFieldFocused.wrappedValue = true
                        }
                    }
                    .onChange(of: query) { _, _ in
                        let updated = recomputeMatches()
                        let latestIndex = max(0, updated.count - 1)
                        activeMatchIndex = latestIndex
                        activeMatchMessageId = updated.last
                        if let targetId = updated.last {
                            onJump(targetId)
                        }
                    }
                    .onChange(of: messagesVersion) { _, _ in
                        guard isSearchBarVisible, !query.isEmpty else { return }
                        let anchoredId = activeMatchMessageId
                            ?? (cachedMatchIds.indices.contains(activeMatchIndex)
                                ? cachedMatchIds[activeMatchIndex]
                                : nil)
                        let updated = recomputeMatches()
                        let remapped = ChatInChatSearchMatchPolicy.remappedIndex(
                            activeMessageId: anchoredId,
                            previousIndex: activeMatchIndex,
                            in: updated
                        )
                        activeMatchIndex = remapped
                        activeMatchMessageId = updated.indices.contains(remapped) ? updated[remapped] : nil
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .frame(minWidth: 28, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索关键词")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.5)
                    )
            )

            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(total > 0 ? "\(clampedIndex + 1)/\(total)" : "0/0")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)

                HStack(spacing: 0) {
                    Button {
                        guard total > 0 else { return }
                        HCHaptics.selection()
                        let next = (clampedIndex - 1 + total) % total
                        activeMatchIndex = next
                        activeMatchMessageId = matches[next]
                        onJump(matches[next])
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.caption.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(total > 0 ? palette.textPrimary : palette.textMuted)
                    .disabled(total == 0)
                    .accessibilityLabel("上一条匹配消息")

                    Button {
                        guard total > 0 else { return }
                        HCHaptics.selection()
                        let next = (clampedIndex + 1) % total
                        activeMatchIndex = next
                        activeMatchMessageId = matches[next]
                        onJump(matches[next])
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(total > 0 ? palette.textPrimary : palette.textMuted)
                    .disabled(total == 0)
                    .accessibilityLabel("下一条匹配消息")
                }
            }

            Button("完成") {
                onDismiss()
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(palette.accent)
            .frame(minHeight: 44)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 4)
        .background(palette.canvas)
        .overlay(alignment: .bottom) {
            Divider().overlay(palette.border.opacity(0.5))
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }
}
