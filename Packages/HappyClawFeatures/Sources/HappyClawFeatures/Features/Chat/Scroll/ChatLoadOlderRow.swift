import HappyClawDesignSystem
import SwiftUI

/// The "加载更早消息" row every list engine shows above the oldest rendered message. Engines add
/// their own trigger: the SwiftUI list and the Mac table load from `onAppear`, the collection
/// view from `willDisplay`.
struct ChatLoadOlderButton: View {
    let isLoading: Bool
    let action: () -> Void
    @Environment(\.hcPalette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "clock.arrow.circlepath").font(.caption)
                }
                Text(isLoading ? "正在加载更早消息…" : "加载更早消息")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .hcPaperCard(cornerRadius: 16)
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
    }
}

/// When the load-older row of the SwiftUI list and the Mac table loads a page by itself as it
/// scrolls into view: only after the reader actually scrolled up away from the bottom (an
/// initial landing far from the bottom does not count, or opening a session would release page
/// after page), and once per oldest rendered message so short conversations never loop.
enum ChatLoadOlderAutoPagination {
    static func shouldAutoLoad(
        isLoading: Bool,
        isUserScrolling: Bool,
        isFarFromBottom: Bool,
        renderedStartIndex: Int,
        hasSettledInitialScroll: Bool,
        isRestoringAnchor: Bool,
        oldestId: String?,
        lastAutoLoadedOldestId: String?
    ) -> Bool {
        guard !isLoading,
              isUserScrolling || (isFarFromBottom && (renderedStartIndex == 0 || (hasSettledInitialScroll && !isRestoringAnchor))),
              let oldestId, oldestId != lastAutoLoadedOldestId else { return false }
        return true
    }
}

/// When the collection list's pagination row fetches the next older page by itself.
enum ChatCollectionPagination {
    static func shouldAutoLoad(
        isLoading: Bool,
        hasOlderMessages: Bool,
        isUserScrolling: Bool,
        isFarFromBottom: Bool,
        oldestId: String?,
        lastAutoLoadedOldestId: String?
    ) -> Bool {
        guard !isLoading, hasOlderMessages, isUserScrolling || isFarFromBottom,
              let oldestId, oldestId != lastAutoLoadedOldestId else { return false }
        return true
    }
}
