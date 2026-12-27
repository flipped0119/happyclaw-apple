import Foundation
import HappyClawKit

// MARK: - Pure Unseen Bottom Message Counter (Ignores Prepended Older Pages)

/// Computes how many genuinely NEW messages were appended after `previousTailId`.
/// Prepending older history pages (e.g. `loadOlderMessages`) keeps the same tail ID and returns 0.
public enum HCUnseenMessageCounter {
    public static func appendedCount(previousTailId: String?, messages: [ChatMessage]) -> Int {
        guard let previousTailId, !messages.isEmpty else { return 0 }
        guard let prevIndex = messages.lastIndex(where: { $0.id == previousTailId }) else {
            return 0
        }
        return max(0, messages.count - 1 - prevIndex)
    }
}
