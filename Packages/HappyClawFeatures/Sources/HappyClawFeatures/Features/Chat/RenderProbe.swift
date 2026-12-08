#if DEBUG
import Foundation
import SwiftUI

/// Counts `body` evaluations of chat views in DEBUG builds (#114).
///
/// Views call `hit` at the top of `body` with the scope from their environment. A test creates its
/// own `Scope`, attaches it to the view tree it hosts with `.renderProbeScope(_:)` and reads
/// `count(_:in:)`; views outside any scope count nothing. The scope travels with the view tree
/// rather than the test's task: SwiftUI evaluates bodies from the run loop as well as from the
/// test's own layout calls, so a task-local value would miss part of them, and suites that run in
/// parallel would share a single global counter. The type is compiled out of Release builds.
enum RenderProbe {
    static let chatMessageRow = "ChatMessageRow"
    static let markdownProseText = "MarkdownProseText"
    static let sealedMarkdownBlock = "MarkdownBlockView.sealed"
    static let openMarkdownBlock = "MarkdownBlockView.open"
    static let markdownCodeBlockView = "MarkdownCodeBlockView"
    /// A code block body that shows highlighted (not plain) text.
    static let highlightedCodeShown = "MarkdownCodeBlockView.highlighted"
    static let sessionListRow = "SessionListRowView"
    static let sessionAutomationGroupRow = "AutomationGroupRowView"

    struct Scope: Hashable, Sendable {
        let id = UUID()
    }

    private final class Counters: @unchecked Sendable {
        let lock = NSLock()
        var values: [Scope: [String: Int]] = [:]
    }

    private static let counters = Counters()

    static func hit(_ name: String, scope: Scope?) {
        guard let scope else { return }
        counters.lock.lock(); defer { counters.lock.unlock() }
        counters.values[scope, default: [:]][name, default: 0] += 1
    }

    static func count(_ name: String, in scope: Scope) -> Int {
        counters.lock.lock(); defer { counters.lock.unlock() }
        return counters.values[scope]?[name] ?? 0
    }

    static func reset(_ scope: Scope) {
        counters.lock.lock(); defer { counters.lock.unlock() }
        counters.values[scope] = nil
    }
}

private struct RenderProbeScopeKey: EnvironmentKey {
    static let defaultValue: RenderProbe.Scope? = nil
}

extension EnvironmentValues {
    var renderProbeScope: RenderProbe.Scope? {
        get { self[RenderProbeScopeKey.self] }
        set { self[RenderProbeScopeKey.self] = newValue }
    }
}

extension View {
    /// Counts this view tree's probe hits under `scope`.
    func renderProbeScope(_ scope: RenderProbe.Scope) -> some View {
        environment(\.renderProbeScope, scope)
    }
}
#endif
