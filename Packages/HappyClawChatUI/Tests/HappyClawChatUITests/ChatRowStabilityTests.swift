import CoreGraphics
import SwiftUI
import Testing
@testable import HappyClawChatUI

@MainActor
struct ChatRowStabilityTests {
    @Test func rowUIStateSurvivesAndFallsBack() {
        let store = ChatRowUIStateStore()
        let key = ChatRowUIStateStore.key(scope: "m1", part: "userBubble")
        #expect(store.isOn(key) == false)
        store.set(key, true)
        #expect(store.isOn(key))
        #expect(store.isOn(ChatRowUIStateStore.key(scope: "m2", part: "userBubble")) == false)

        var local = false
        let fallback = Binding(get: { local }, set: { local = $0 })
        let noStore = ChatRowUIStateStore.binding(nil, scope: "m1", part: "x", fallback: fallback)
        noStore.wrappedValue = true
        #expect(local)
        let noScope = ChatRowUIStateStore.binding(store, scope: nil, part: "x", fallback: fallback)
        noScope.wrappedValue = false
        #expect(local == false)

        let bound = ChatRowUIStateStore.binding(store, scope: "m3", part: "turnTrace", fallback: fallback)
        bound.wrappedValue = true
        #expect(store.isOn(ChatRowUIStateStore.key(scope: "m3", part: "turnTrace")))
        #expect(local == false)
    }

    @Test func readingRowsDoesNotFillTheStore() {
        let store = ChatRowUIStateStore()
        let fallback = Binding.constant(false)
        for i in 0..<5_000 {
            _ = ChatRowUIStateStore.binding(store, scope: "m\(i)", part: "userBubble", fallback: fallback).wrappedValue
        }
        #expect(store.count == 0)
        let open = ChatRowUIStateStore.binding(store, scope: "kept", part: "userBubble", fallback: fallback)
        open.wrappedValue = true
        #expect(store.count == 1)
        #expect(open.wrappedValue)
    }

    @Test func placeholderAspectRatio() {
        #expect(MarkdownImageView.placeholderAspectRatio(pixelSize: .zero) == nil)
        #expect(MarkdownImageView.placeholderAspectRatio(pixelSize: CGSize(width: 400, height: 200)) == 2)
    }

    @Test func mermaidMemoCachesAndCapsSize() {
        let source = "graph TD\nA-->B\nB-->C"
        let first = HCMermaidParseMemo.parsed(source)
        #expect(HCMermaidParseMemo.isCached(source))
        #expect(HCMermaidParseMemo.parsed(source).edges.count == first.edges.count)

        let huge = "graph TD\n" + String(repeating: "A-->B\n", count: 4_000)
        let hugeParsed = HCMermaidParseMemo.parsed(huge)
        #expect(hugeParsed.edges.isEmpty)
        #expect(hugeParsed.isOversized)
    }

    @Test func rowUIStateStoreEnforcesHardLRUCapIncludingTrueFlagsAndCleansOldScopes() {
        let store = ChatRowUIStateStore()
        let firstKey = ChatRowUIStateStore.key(scope: "msg-0", part: "details:0")
        let firstFlag = store.flag(firstKey)
        firstFlag.isOn = true
        // Insert more than flagLimit all-true flags; count must never exceed flagLimit and
        // recently touched keys must survive while oldest entries are evicted (and existing Flag resets).
        let total = ChatRowUIStateStore.flagLimit + 250
        for i in 1 ..< total {
            let k = ChatRowUIStateStore.key(scope: "msg-\(i)", part: "details:0")
            store.set(k, true)
        }
        #expect(store.count <= ChatRowUIStateStore.flagLimit)
        #expect(store.isOn(ChatRowUIStateStore.key(scope: "msg-\(total - 1)", part: "details:0")))
        #expect(!store.isOn(firstKey))
        #expect(!firstFlag.isOn)

        // Prune scopes cleans out old sessions across flags, choices, and code scrolls, resetting observed objects.
        let keepScope = "msg-\(total - 1)"
        let oldScopeFlag = store.flag(ChatRowUIStateStore.key(scope: "old-session-msg", part: "details:0"))
        oldScopeFlag.isOn = true
        store.setChoiceValue(ChatRowUIStateStore.key(scope: keepScope, part: "wrap"), "wrapped")
        store.setChoiceValue(ChatRowUIStateStore.key(scope: "old-session-msg", part: "wrap"), "wrapped")
        _ = store.codeScroll(ChatRowUIStateStore.key(scope: keepScope, part: "code:0"))
        _ = store.codeScroll(ChatRowUIStateStore.key(scope: "old-session-msg", part: "code:0"))

        store.pruneScopes(keeping: [keepScope])
        #expect(!oldScopeFlag.isOn)
        #expect(store.count == 1)
        #expect(store.choiceCount == 1)
        #expect(store.codeScrollCount == 1)
        #expect(store.isOn(ChatRowUIStateStore.key(scope: keepScope, part: "details:0")))

        // `<details>` state part stays unique across block IDs and answer fold parts.
        #expect(HCMarkdownDetailsBlockView.statePart(blockID: 3, foldPart: nil) == "details:3")
        #expect(HCMarkdownDetailsBlockView.statePart(blockID: 3, foldPart: 2) == "details:2:3")
    }
}
