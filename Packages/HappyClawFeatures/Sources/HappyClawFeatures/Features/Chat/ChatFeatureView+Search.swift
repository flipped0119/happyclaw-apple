import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension ChatFeatureView {
    func recomputeSearchMatches() -> [String] {
        let q = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            cachedSearchMatchIds = []
            return []
        }
        let ids = scene.activeMessages.compactMap { msg in
            msg.content.lowercased().contains(q) ? msg.id : nil
        }
        cachedSearchMatchIds = ids
        return ids
    }

    func inChatSearchBar() -> some View {
        let matches = cachedSearchMatchIds
        let total = matches.count
        let clampedIndex = total > 0 ? min(max(activeSearchMatchIndex, 0), total - 1) : 0

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                TextField("在当前会话中搜索消息…", text: inChatSearchQueryBinding)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                    .focused($isSearchFieldFocused)
                    .onAppear {
                        if !inChatSearchQuery.isEmpty {
                            let updated = recomputeSearchMatches()
                            if !updated.isEmpty {
                                let clamped = min(max(activeSearchMatchIndex, 0), updated.count - 1)
                                activeSearchMatchIndex = clamped
                                requestSearchJump(to: updated[clamped])
                            }
                        }
                    }
                    .onChange(of: inChatSearchQuery) { _, _ in
                        let updated = recomputeSearchMatches()
                        activeSearchMatchIndex = max(0, updated.count - 1)
                        if let targetId = updated.last {
                            requestSearchJump(to: targetId)
                        }
                    }
                    .onChange(of: scene.activeMessages.count) { _, _ in
                        if isSearchBarVisible && !inChatSearchQuery.isEmpty {
                            _ = recomputeSearchMatches()
                        }
                    }
                if !inChatSearchQuery.isEmpty {
                    Button {
                        inChatSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                    )
            )

            if !inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(total > 0 ? "\(clampedIndex + 1)/\(total)" : "0/0")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex - 1 + total) % total
                    activeSearchMatchIndex = next
                    requestSearchJump(to: matches[next])
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("上一条匹配消息")

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex + 1) % total
                    activeSearchMatchIndex = next
                    requestSearchJump(to: matches[next])
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("下一条匹配消息")
            }

            Button("完成") {
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                    isSearchBarVisible = false
                    inChatSearchQuery = ""
                    isSearchFieldFocused = false
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(palette.accent)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 8)
        .background(palette.canvas)
        .overlay(alignment: .bottom) {
            Divider().overlay(palette.border.opacity(0.5))
        }
    }
}
