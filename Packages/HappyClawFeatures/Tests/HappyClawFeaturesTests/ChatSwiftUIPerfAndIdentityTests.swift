import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing
#if canImport(UIKit)
import UIKit
#endif

@Suite("Chat SwiftUI perf & identity guards")
@MainActor
struct ChatSwiftUIPerfAndIdentityTests {
    private final class RecordingMenuDispatcher: ChatMessageContextMenuDispatcher {
        var events: [(ChatMessageContextMenuAction, ChatMessageContextMenuDescriptor)] = []

        func perform(
            _ action: ChatMessageContextMenuAction,
            for descriptor: ChatMessageContextMenuDescriptor
        ) {
            events.append((action, descriptor))
        }
    }

    private func sampleMessage(id: String = "msg-1", content: String = "hello") -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: "web:ws1",
            sender: "bot",
            senderName: "HappyClaw",
            content: content,
            timestamp: "2026-12-29T00:00:00Z",
            isFromMe: true
        )
    }

    @Test("ChatRowActionHandler compares by reference identity and dispatches row & menu intents")
    func rowActionHandlerReferenceIdentityAndDispatch() {
        let first = ChatRowActionHandler()
        let second = ChatRowActionHandler()
        #expect(first == first)
        #expect(first != second)

        var receivedRowActions: [String] = []
        var receivedMenuActions: [ChatMessageContextMenuAction] = []
        first.onPerform = { action in
            receivedRowActions.append(action.id)
        }
        first.onMenuAction = { action, _ in
            receivedMenuActions.append(action)
        }

        let msg = sampleMessage()
        first.perform(ChatRowAction(message: msg, kind: .selectText))
        #expect(receivedRowActions == ["select|msg-1"])

        let descriptor = ChatMessageContextMenuDescriptor(
            messageId: msg.id,
            chatJid: msg.chatJid,
            content: msg.content,
            canDelete: true,
            deleteBusy: false
        )
        first.perform(.copyAll, for: descriptor)
        first.perform(.delete, for: descriptor)
        #expect(receivedMenuActions == [.copyAll, .delete])
    }

    @Test("ChatImagePreviewHandler compares by reference identity and manages presentedRequest")
    func imagePreviewHandlerIdentityAndPresentation() {
        let handler = ChatImagePreviewHandler()
        let other = ChatImagePreviewHandler()
        #expect(handler == handler)
        #expect(handler != other)
        #expect(handler.presentedRequest == nil)

        let attachment = MessageAttachment(data: "AAAA", mimeType: "image/png")
        let request = ChatImagePreviewRequest.attachment(
            chatJid: "web:ws1",
            messageId: "msg-1",
            attachmentIndex: 0,
            attachment: attachment
        )
        handler.present(request)
        #expect(handler.presentedRequest?.id == request.id)

        handler.dismiss()
        #expect(handler.presentedRequest == nil)

        var forwardedIDs: [String] = []
        let custom = ChatImagePreviewHandler { req in forwardedIDs.append(req.id) }
        custom.present(request)
        #expect(forwardedIDs == [request.id])
        #expect(custom.presentedRequest == nil)
    }

    @Test("ChatMermaidPreviewHandler compares by reference identity and manages presentedRequest")
    func mermaidPreviewHandlerIdentityAndPresentation() {
        let handler = ChatMermaidPreviewHandler()
        let other = ChatMermaidPreviewHandler()
        #expect(handler == handler)
        #expect(handler != other)
        #expect(handler.presentedRequest == nil)

        let source = "graph TD\nA-->B"
        let request = HCMermaidFullscreenRequest(
            source: source,
            parsed: HCMermaidParseMemo.parsed(source),
            initialMode: .diagram
        )
        handler.present(request)
        #expect(handler.presentedRequest == request)

        handler.dismiss()
        #expect(handler.presentedRequest == nil)

        var forwarded: [HCMermaidFullscreenRequest] = []
        let custom = ChatMermaidPreviewHandler { forwarded.append($0) }
        custom.present(request)
        #expect(forwarded == [request])
        #expect(custom.presentedRequest == nil)
    }

    @Test("ChatMessageContextMenuProvider compares by pure descriptor value and dispatcher identity")
    func contextMenuProviderValueAndDispatcherEquality() {
        let dispatcherA = RecordingMenuDispatcher()
        let dispatcherB = RecordingMenuDispatcher()
        let base = ChatMessageContextMenuDescriptor(
            messageId: "m1",
            chatJid: "web:ws1",
            content: "看 https://example.com 和 `src/app.swift`",
            hasVisibleText: true,
            canDelete: true,
            deleteBusy: false
        )

        let p1 = ChatMessageContextMenuProvider(descriptor: base, dispatcher: dispatcherA)
        let p2 = ChatMessageContextMenuProvider(descriptor: base, dispatcher: dispatcherA)
        #expect(p1 == p2)
        #expect(p1.descriptor == base)
        #expect(p1.dispatcher === dispatcherA)

        let differentDispatcher = ChatMessageContextMenuProvider(descriptor: base, dispatcher: dispatcherB)
        #expect(p1 != differentDispatcher)

        let busyDescriptor = ChatMessageContextMenuDescriptor(
            messageId: "m1",
            chatJid: "web:ws1",
            content: "看 https://example.com 和 `src/app.swift`",
            hasVisibleText: true,
            canDelete: true,
            deleteBusy: true
        )
        #expect(p1 != ChatMessageContextMenuProvider(descriptor: busyDescriptor, dispatcher: dispatcherA))

        let differentContent = ChatMessageContextMenuDescriptor(
            messageId: "m1",
            chatJid: "web:ws1",
            content: "另一段内容",
            hasVisibleText: true,
            canDelete: true,
            deleteBusy: false
        )
        #expect(p1 != ChatMessageContextMenuProvider(descriptor: differentContent, dispatcher: dispatcherA))
    }

    #if canImport(UIKit)
    @Test("Structured ChatMessageContextMenuProvider builds UIMenu without closure environment keys")
    func structuredContextMenuProviderBuildsNativeMenu() throws {
        let dispatcher = RecordingMenuDispatcher()
        let descriptor = ChatMessageContextMenuDescriptor(
            messageId: "m42",
            chatJid: "web:ws1",
            content: "查看 https://example.com/docs 和 `Sources/App.swift`",
            hasVisibleText: true,
            canDelete: true,
            deleteBusy: false
        )
        let provider = ChatMessageContextMenuProvider(descriptor: descriptor, dispatcher: dispatcher)
        let menu = provider.makeMenu { _ in }

        let topTitles = menu.children.compactMap { ($0 as? UIAction)?.title }
        #expect(topTitles == ["分享回复", "复制全文", "自由选择文本", "引用并追问"])

        let inlineMenus = menu.children.compactMap { $0 as? UIMenu }
        #expect(inlineMenus.contains { $0.title == "链接" })
        #expect(inlineMenus.contains { $0.title == "文件" })
        let deleteSection = try #require(inlineMenus.last)
        let deleteAction = try #require(deleteSection.children.first as? UIAction)
        #expect(deleteAction.title == "删除消息")
        #expect(deleteAction.attributes.contains(.destructive))
        #expect(!deleteAction.attributes.contains(.disabled))
    }
    #endif

    @Test("ChatRowUIStateStore labeled subscripts back KeyPath bindings without eager flag allocation")
    func rowUIStateStoreSubscriptBindings() {
        let store = ChatRowUIStateStore()
        let key = ChatRowUIStateStore.key(scope: "msg-1", part: "userBubble")

        #expect(store[flag: key] == false)
        #expect(store.count == 0)

        @Bindable var bindable = store
        let keyPathBinding = $bindable[flag: key]
        #expect(keyPathBinding.wrappedValue == false)
        #expect(store.count == 0)

        keyPathBinding.wrappedValue = true
        #expect(store[flag: key] == true)
        #expect(store.count == 1)

        var fallbackValue = false
        let fallback = Binding(get: { fallbackValue }, set: { fallbackValue = $0 })
        let factoryBinding = ChatRowUIStateStore.binding(store, scope: "msg-1", part: "userBubble", fallback: fallback)
        #expect(factoryBinding.wrappedValue == true)
        factoryBinding.wrappedValue = false
        #expect(store[flag: key] == false)
        #expect(fallbackValue == false)

        // Fallback path when store or scope is missing still mutates local state.
        let emptyScopeBinding = ChatRowUIStateStore.binding(store, scope: "", part: "userBubble", fallback: fallback)
        emptyScopeBinding.wrappedValue = true
        #expect(fallbackValue == true)

        // Code-block fold subscript respects streamed long code fingerprints and explicit collapse.
        let codeKey = ChatRowUIStateStore.key(scope: "msg-2", part: "code:b0")
        let fp = 123_456
        store.noteStreamedLongCode(fp)
        #expect(store[codeExpanded: codeKey, fingerprint: fp] == true)
        let codeBinding = ChatRowUIStateStore.codeBinding(
            store,
            scope: "msg-2",
            part: "code:b0",
            fingerprint: { fp },
            fallback: fallback
        )
        #expect(codeBinding.wrappedValue == true)
        codeBinding.wrappedValue = false
        #expect(store[codeExpanded: codeKey, fingerprint: fp] == false)

        // Raw choice subscript reads/writes cleanly.
        let choiceKey = ChatRowUIStateStore.key(scope: "msg-3", part: "mermaid-mode")
        #expect(store[choiceRaw: choiceKey] == nil)
        store[choiceRaw: choiceKey] = "source"
        #expect(store[choiceRaw: choiceKey] == "source")
        store[choiceRaw: choiceKey] = nil
        #expect(store[choiceRaw: choiceKey] == nil)
    }

    @Test("ChatScrollSelectionGate @Entry environment key defaults to nil and preserves gate identity")
    func scrollSelectionGateEnvironmentEntryAndTransitions() {
        var env = EnvironmentValues()
        #expect(env.chatScrollSelectionGate == nil)

        let gate = ChatScrollSelectionGate()
        env.chatScrollSelectionGate = gate
        #expect(env.chatScrollSelectionGate === gate)
        #expect(ChatScrollSelectionGate.allowsUserBubbleSelection(isScrolling: gate.isScrolling))

        gate.update(scrollPhase: .interacting)
        #expect(gate.isScrolling)
        #expect(!ChatScrollSelectionGate.allowsUserBubbleSelection(isScrolling: gate.isScrolling))

        gate.reset()
        #expect(!gate.isScrolling)
        #expect(ChatScrollSelectionGate.allowsUserBubbleSelection(isScrolling: gate.isScrolling))
    }

    #if DEBUG
    @Test("RenderProbe @Entry environment scope defaults to nil and round-trips")
    func renderProbeEnvironmentEntry() {
        var env = EnvironmentValues()
        #expect(env.renderProbeScope == nil)

        let scope = RenderProbe.Scope()
        env.renderProbeScope = scope
        #expect(env.renderProbeScope == scope)
    }
    #endif
}
