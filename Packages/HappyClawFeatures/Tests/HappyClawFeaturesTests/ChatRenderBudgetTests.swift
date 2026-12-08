import Foundation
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
        let defaults = try #require(UserDefaults(suiteName: suite))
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

    @Test("RenderProbe counts per name and resets")
    func renderProbeCounts() {
        RenderProbe.reset()
        RenderProbe.hit("a")
        RenderProbe.hit("a")
        RenderProbe.hit("b")
        #expect(RenderProbe.count("a") == 2)
        #expect(RenderProbe.count("b") == 1)
        RenderProbe.reset()
        #expect(RenderProbe.count("a") == 0)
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

    /// Lets observation invalidations reach the hosting view, then lays it out.
    private func settle(_ view: NSView) async throws {
        try await Task.sleep(for: .milliseconds(80))
        view.layoutSubtreeIfNeeded()
    }

    @Test("Sending a message (isSending and the outbox change) evaluates no existing row body (3.3)")
    func isSendingEvaluatesNoRow() async throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let messages = (0..<12).map { message("m\($0)", fromMe: $0.isMultiple(of: 2)) }
        let (window, hosting) = host(RowsHost(messages: messages).environment(store))
        defer { window.close() }
        try await settle(hosting)
        #expect(RenderProbe.count(RenderProbe.chatMessageRow) >= messages.count)

        RenderProbe.reset()
        store.sendingSessionKeys.insert(sessionKey)
        store.pendingOutgoing["new"] = pending("new", isSending: true)
        try await settle(hosting)
        store.sendingSessionKeys.remove(sessionKey)
        store.pendingOutgoing["new"] = nil
        try await settle(hosting)
        #expect(RenderProbe.count(RowsHost.probe) >= 2) // The list itself did re-evaluate.
        #expect(RenderProbe.count(RenderProbe.chatMessageRow) == 0)

        // Control: a change that belongs to one row re-evaluates that row only.
        RenderProbe.reset()
        store.interruptedReplyErrors = ["m0": "boom"]
        try await settle(hosting)
        #expect((1...2).contains(RenderProbe.count(RenderProbe.chatMessageRow)))
    }

    @Test("Streaming 40 blocks evaluates each sealed block at most once (3.2)")
    func streamingSealsEachBlockOnce() async throws {
        RenderProbe.reset()
        let blocks = (1...40).map { "第 \($0) 段：这是一段 **加粗** 与 `inline code` 的说明文字，用来模拟逐字输出。" }
        let full = Array(blocks.joined(separator: "\n\n"))
        let (window, hosting) = host(MarkdownProseText(content: "", allowSelection: false, isStreaming: true))
        defer { window.close() }
        var updates = 0
        var offset = 0
        while offset < full.count {
            offset = min(full.count, offset + 6) // A few characters per delta, like token streaming.
            hosting.rootView = MarkdownProseText(content: String(full[0..<offset]), allowSelection: false, isStreaming: true)
            hosting.layoutSubtreeIfNeeded()
            updates += 1
        }
        let sealed = RenderProbe.count(RenderProbe.sealedMarkdownBlock)
        let open = RenderProbe.count(RenderProbe.openMarkdownBlock)
        #expect(updates > 200, "updates=\(updates)")
        #expect(sealed <= 40, "sealed=\(sealed) open=\(open) updates=\(updates)")
        #expect(open <= updates + 1, "sealed=\(sealed) open=\(open) updates=\(updates)")

        // Settling the reply re-evaluates the last block once; repeating it evaluates nothing.
        hosting.rootView = MarkdownProseText(content: String(full), allowSelection: false, isStreaming: false)
        hosting.layoutSubtreeIfNeeded()
        RenderProbe.reset()
        hosting.rootView = MarkdownProseText(content: String(full), allowSelection: false, isStreaming: false)
        hosting.layoutSubtreeIfNeeded()
        #expect(RenderProbe.count(RenderProbe.sealedMarkdownBlock) == 0)
        #expect(RenderProbe.count(RenderProbe.openMarkdownBlock) == 0)
    }
    #endif
}

#if os(macOS)
/// Stands in for the chat list: like `ChatFeatureView`, it reads `isSending` and the outbox itself.
private struct RowsHost: View {
    static let probe = "RowsHost"
    @Environment(AppStore.self) private var store
    let messages: [ChatMessage]

    var body: some View {
        let _ = RenderProbe.hit(Self.probe)
        let _ = (store.isSending, store.pendingOutgoing.count)
        VStack(spacing: 0) {
            ForEach(messages) { message in
                ChatMessageRow(message: message, state: ChatMessageRowState(message: message, store: store)).equatable()
            }
        }
    }
}
#endif
