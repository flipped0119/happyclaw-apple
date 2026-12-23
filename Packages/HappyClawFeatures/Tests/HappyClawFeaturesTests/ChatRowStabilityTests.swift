import CoreGraphics
import SwiftUI
import Testing
@testable import HappyClawFeatures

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
}
