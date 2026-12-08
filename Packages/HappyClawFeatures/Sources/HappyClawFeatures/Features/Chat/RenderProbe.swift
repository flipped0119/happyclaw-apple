#if DEBUG
import Foundation

/// Counts `body` evaluations of chat views in DEBUG builds (#114).
///
/// Views call `hit` at the top of `body`; tests reset the counters, drive a change and read
/// `count` to check which views re-evaluated. The whole type is compiled out of Release builds,
/// so the calls (each wrapped in `#if DEBUG`) cost nothing there.
enum RenderProbe {
    static let chatMessageRow = "ChatMessageRow"
    static let markdownProseText = "MarkdownProseText"
    static let sealedMarkdownBlock = "MarkdownBlockView.sealed"
    static let openMarkdownBlock = "MarkdownBlockView.open"
    static let markdownCodeBlockView = "MarkdownCodeBlockView"

    private final class Counters: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: Int] = [:]
    }

    private static let counters = Counters()

    static func hit(_ name: String) {
        counters.lock.lock(); defer { counters.lock.unlock() }
        counters.values[name, default: 0] += 1
    }

    static func count(_ name: String) -> Int {
        counters.lock.lock(); defer { counters.lock.unlock() }
        return counters.values[name] ?? 0
    }

    static func reset() {
        counters.lock.lock(); defer { counters.lock.unlock() }
        counters.values.removeAll()
    }
}
#endif
