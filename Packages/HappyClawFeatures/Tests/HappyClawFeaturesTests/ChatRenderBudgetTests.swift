// RenderProbe is compiled out of Release builds, and release CI also runs the tests with -O.
#if DEBUG
import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif

private final class RenderBudgetCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

/// #114 render budget: which chat views re-evaluate `body`, counted with the DEBUG `RenderProbe`.
@Suite("Chat render budget (#114)", .serialized)
@MainActor
struct ChatRenderBudgetTests {
    private let workspaceJid = "web:w1"
    private let sessionId = "s1"

    private func makeStore() throws -> (AppStore, UserDefaults, String) {
        let suite = "io.happyclaw.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = AppStore(
            keychain: RenderBudgetCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false
        )
        store.selectedWorkspaceJid = workspaceJid
        store.selectedSessionId = sessionId
        return (store, defaults, suite)
    }

    private var sessionKey: String { SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId) }

    private func message(_ id: String, fromMe: Bool, content: String = "正文 **加粗** 与 `code`") -> ChatMessage {
        ChatMessage(
            id: id, chatJid: sessionKey, sender: fromMe ? "assistant" : "u1",
            senderName: fromMe ? "HappyClaw" : "me", content: content,
            timestamp: "2026-12-08T00:00:00Z", isFromMe: fromMe
        )
    }

    private func pending(_ id: String, isSending: Bool, canAutoRetry: Bool = true, waiting: Bool = false,
                         error: String? = nil, createdAt: Date = Date()) -> PendingOutgoingMessage {
        PendingOutgoingMessage(
            id: id, sessionKey: sessionKey, content: id, attachments: [], mode: .queue,
            timestamp: "2026-12-08T00:00:00Z", createdAt: createdAt, error: error, isSending: isSending,
            canAutoRetry: canAutoRetry, isWaitingAutoRetry: waiting
        )
    }

    // MARK: - Row state values

    @Test("isSending reaches a row only while it shows a retry button")
    func isSendingOnlyAffectsRowsWithRetry() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let plain = message("a1", fromMe: true)
        let interrupted = message("a2", fromMe: true)
        store.interruptedReplyErrors = [interrupted.id: "boom"]

        let plainIdle = ChatMessageRowState(message: plain, store: store)
        let interruptedIdle = ChatMessageRowState(message: interrupted, store: store)
        store.sendingSessionKeys.insert(sessionKey)
        #expect(store.isSending)
        #expect(ChatMessageRowState(message: plain, store: store) == plainIdle)
        let interruptedSending = ChatMessageRowState(message: interrupted, store: store)
        #expect(interruptedSending != interruptedIdle)
        #expect(interruptedSending.retryDisabled)
        #expect(interruptedSending.interruptedError == "boom")
    }

    @Test("Outbox entries map to the pending state the row shows")
    func pendingStates() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = Date(timeIntervalSince1970: 1_000)
        store.pendingOutgoing = [
            "head": pending("head", isSending: false, canAutoRetry: false, error: "失败", createdAt: base),
            "next": pending("next", isSending: false, createdAt: base.addingTimeInterval(1)),
        ]
        let head = ChatMessageRowState(message: message("head", fromMe: false), store: store)
        #expect(head.pending == .failed)
        #expect(head.pendingError == "失败")
        #expect(!head.canDelete) // Pending messages are never deletable.
        #expect(ChatMessageRowState(message: message("next", fromMe: false), store: store).pending == .blocked(headID: "head"))

        store.pendingOutgoing = ["w": pending("w", isSending: false, waiting: true), "s": pending("s", isSending: true)]
        #expect(ChatMessageRowState(message: message("w", fromMe: false), store: store).pending == .waitingAutoRetry)
        let sending = ChatMessageRowState(message: message("s", fromMe: false), store: store)
        #expect(sending.pending == .sending)
        #expect(!ChatMessageRowState.showsRetry(interruptedError: nil, pending: sending.pending))
    }

    @Test("Rows compare by message and state only")
    func rowEquality() {
        let state = ChatMessageRowState(canDelete: true)
        let row = ChatMessageRow(message: message("a1", fromMe: true), state: state)
        #expect(row == ChatMessageRow(message: message("a1", fromMe: true), state: state))
        #expect(row != ChatMessageRow(message: message("a1", fromMe: true, content: "改了"), state: state))
        #expect(row != ChatMessageRow(message: message("a1", fromMe: true), state: ChatMessageRowState(canDelete: false)))
    }

    @Test("Markdown blocks compare by value; only the last block of a streaming reply is open")
    func markdownBlockEquality() {
        let block = MarkdownBlock.paragraph(id: 0, text: "x")
        let view = MarkdownBlockView(block: block, sealed: true, allowSelection: true, exportMode: false, browserURL: nil)
        #expect(view == MarkdownBlockView(block: block, sealed: true, allowSelection: true, exportMode: false, browserURL: nil))
        #expect(view != MarkdownBlockView(block: block, sealed: false, allowSelection: true, exportMode: false, browserURL: nil))
        #expect(view != MarkdownBlockView(block: .paragraph(id: 0, text: "y"), sealed: true, allowSelection: true,
                                          exportMode: false, browserURL: nil))
        #expect(MarkdownBlockView.isSealed(block, lastID: 1, isStreaming: true))
        #expect(!MarkdownBlockView.isSealed(block, lastID: 0, isStreaming: true))
        #expect(MarkdownBlockView.isSealed(block, lastID: 0, isStreaming: false))
    }

    @Test("RenderProbe counts per scope and name, and ignores unscoped hits")
    func renderProbeCounts() {
        let probe = RenderProbe.Scope()
        let other = RenderProbe.Scope()
        RenderProbe.hit("a", scope: probe)
        RenderProbe.hit("a", scope: probe)
        RenderProbe.hit("b", scope: probe)
        RenderProbe.hit("a", scope: other)
        RenderProbe.hit("a", scope: nil)
        #expect(RenderProbe.count("a", in: probe) == 2)
        #expect(RenderProbe.count("b", in: probe) == 1)
        #expect(RenderProbe.count("a", in: other) == 1)
        RenderProbe.reset(probe)
        #expect(RenderProbe.count("a", in: probe) == 0)
        #expect(RenderProbe.count("a", in: other) == 1)
        RenderProbe.reset(other)
    }

    #if os(macOS)
    // MARK: - Body evaluation counts (hosted views)

    private func host<V: View>(_ view: V) -> (NSWindow, NSHostingView<V>) {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 4_000)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false // ARC owns it; AppKit's release on close would over-release.
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    /// Lays the view out until `condition` holds, giving the main run loop a turn in between so
    /// observation invalidations and `.task` results reach the hosted views. Gives up after `limit`.
    @discardableResult
    private func settle(_ view: NSView, limit: Duration = .seconds(5), until condition: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        while true {
            view.layoutSubtreeIfNeeded()
            if condition() { return true }
            if clock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Sending a message (isSending and the outbox change) evaluates no existing row body (3.3)")
    func isSendingEvaluatesNoRow() async throws {
        let probe = RenderProbe.Scope()
        defer { RenderProbe.reset(probe) }
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let messages = (0..<12).map { message("m\($0)", fromMe: $0.isMultiple(of: 2)) }
        let (window, hosting) = host(RowsHost(messages: messages).environment(store).renderProbeScope(probe))
        defer { window.close() }
        let rows = { RenderProbe.count(RenderProbe.chatMessageRow, in: probe) }
        let lists = { RenderProbe.count(RowsHost.probe, in: probe) }
        let settled1 = try await settle(hosting) { rows() >= messages.count }
        #expect(settled1, "rows() >= messages.count")

        RenderProbe.reset(probe)
        store.sendingSessionKeys.insert(sessionKey)
        store.pendingOutgoing["new"] = pending("new", isSending: true)
        // Wait for the list itself to re-evaluate: its rows are evaluated in the same pass if at all.
        let settled2 = try await settle(hosting) { lists() >= 1 }
        #expect(settled2, "lists() >= 1")
        store.sendingSessionKeys.remove(sessionKey)
        store.pendingOutgoing["new"] = nil
        let settled3 = try await settle(hosting) { lists() >= 2 }
        #expect(settled3, "lists() >= 2")
        #expect(rows() == 0)

        // Control: a change that belongs to one row re-evaluates that row only. The rows' state is
        // built in the ForEach content, which SwiftUI re-runs without the list's own body.
        RenderProbe.reset(probe)
        store.interruptedReplyErrors = ["m0": "boom"]
        let settled4 = try await settle(hosting) { rows() >= 1 }
        #expect(settled4, "rows() >= 1")
        #expect((1...2).contains(rows()), "rows=\(rows())")
    }

    /// #126 review: a block whose cache key exceeded ~17 KB stayed plain forever. 600 lines is that
    /// case (~20 KB); 9 000 lines (~306 KB) is over the shared cache's per-entry bound, so only the
    /// view's own result can show it highlighted.
    @Test("Large code blocks end up highlighted whether or not the shared cache keeps them",
          arguments: [600, 9_000])
    func largeCodeBlockIsHighlighted(lines: Int) async throws {
        let probe = RenderProbe.Scope()
        defer { RenderProbe.reset(probe) }
        let code = String(repeating: "let value = compute(1) // padding\n", count: lines)
        let block = MarkdownBlock.codeBlock(id: 0, language: "swift", code: code)
        let view = MarkdownBlockView(block: block, sealed: true, allowSelection: true, exportMode: false, browserURL: nil)
        let (window, hosting) = host(view.renderProbeScope(probe))
        defer { window.close() }
        let shown = try await settle(hosting, limit: .seconds(30)) {
            RenderProbe.count(RenderProbe.highlightedCodeShown, in: probe) >= 1
        }
        #expect(shown, "code block bodies=\(RenderProbe.count(RenderProbe.markdownCodeBlockView, in: probe))")
    }

    @Test("Deferred code stays plain and starts highlighting when selection becomes available")
    func deferredCodeBlockHighlightsWhenEnabled() async throws {
        let probe = RenderProbe.Scope()
        defer { RenderProbe.reset(probe) }
        let code = "let value = 42 // \(UUID().uuidString)"
        let block = MarkdownBlock.codeBlock(id: 0, language: "swift", code: code)
        func view(allowSelection: Bool) -> some View {
            MarkdownBlockView(block: block, sealed: true, allowSelection: allowSelection,
                              exportMode: false, browserURL: nil)
                .renderProbeScope(probe)
        }
        let (window, hosting) = host(view(allowSelection: false))
        defer { window.close() }
        let initiallyEvaluated = try await settle(hosting) {
            RenderProbe.count(RenderProbe.markdownCodeBlockView, in: probe) >= 1
        }
        #expect(initiallyEvaluated)
        #expect(RenderProbe.count(RenderProbe.highlightedCodeShown, in: probe) == 0)

        hosting.rootView = view(allowSelection: true)
        let highlighted = try await settle(hosting) {
            RenderProbe.count(RenderProbe.highlightedCodeShown, in: probe) >= 1
        }
        #expect(highlighted)
    }

    /// One concrete type for every root assigned to a hosting view, scoped to `probe`.
    private func scoped(_ view: MarkdownProseText, _ probe: RenderProbe.Scope) -> some View {
        view.renderProbeScope(probe)
    }

    @Test("Streaming 40 blocks evaluates each sealed block at most once (3.2)")
    func streamingSealsEachBlockOnce() async throws {
        let probe = RenderProbe.Scope()
        defer { RenderProbe.reset(probe) }
        let blocks = (1...40).map { "第 \($0) 段：这是一段 **加粗** 与 `inline code` 的说明文字，用来模拟逐字输出。" }
        let full = Array(blocks.joined(separator: "\n\n"))
        let (window, hosting) = host(scoped(MarkdownProseText(content: "", allowSelection: false, isStreaming: true), probe))
        defer { window.close() }
        var updates = 0
        var offset = 0
        while offset < full.count {
            offset = min(full.count, offset + 6) // A few characters per delta, like token streaming.
            hosting.rootView = scoped(MarkdownProseText(content: String(full[0..<offset]), allowSelection: false, isStreaming: true), probe)
            hosting.layoutSubtreeIfNeeded()
            updates += 1
        }
        let sealed = RenderProbe.count(RenderProbe.sealedMarkdownBlock, in: probe)
        let open = RenderProbe.count(RenderProbe.openMarkdownBlock, in: probe)
        #expect(updates > 200, "updates=\(updates)")
        #expect(sealed <= 40, "sealed=\(sealed) open=\(open) updates=\(updates)")
        #expect(open <= updates + 1, "sealed=\(sealed) open=\(open) updates=\(updates)")

        // Settling the reply re-evaluates the last block once; repeating it evaluates nothing.
        hosting.rootView = scoped(MarkdownProseText(content: String(full), allowSelection: false, isStreaming: false), probe)
        hosting.layoutSubtreeIfNeeded()
        RenderProbe.reset(probe)
        hosting.rootView = scoped(MarkdownProseText(content: String(full), allowSelection: false, isStreaming: false), probe)
        hosting.layoutSubtreeIfNeeded()
        #expect(RenderProbe.count(RenderProbe.sealedMarkdownBlock, in: probe) == 0)
        #expect(RenderProbe.count(RenderProbe.openMarkdownBlock, in: probe) == 0)
    }
    #endif
}

#if os(macOS)
/// Stands in for the chat list: like `ChatFeatureView`, it reads `isSending` and the outbox itself.
private struct RowsHost: View {
    static let probe = "RowsHost"
    @Environment(AppStore.self) private var store
    @Environment(\.renderProbeScope) private var probeScope
    let messages: [ChatMessage]

    var body: some View {
        let _ = RenderProbe.hit(Self.probe, scope: probeScope)
        let _ = (store.isSending, store.pendingOutgoing.count)
        VStack(spacing: 0) {
            ForEach(messages) { message in
                ChatMessageRow(message: message, state: ChatMessageRowState(message: message, store: store)).equatable()
            }
        }
    }
}
#endif
#endif
