import CoreGraphics
import HappyClawChatUI
import HappyClawKit
@testable import HappyClawFeatures
import Testing
#if canImport(UIKit)
import UIKit
#endif

@Suite("Chat page performance and focus")
struct ChatPagePerfTests {
    @Test func liveTurnStateIgnoresTokensAndTracksTransitions() {
        #expect(ChatLiveTurnState() == ChatLiveTurnState(reducer: StreamTurnReducer()))
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "A"))
        let first = ChatLiveTurnState(reducer: reducer)
        #expect(first.isVisible && first.isActivelyRunning)
        for i in 0..<50 {
            reducer.apply(StreamEventPayload(eventType: "text_delta", text: "t\(i) "))
            #expect(ChatLiveTurnState(reducer: reducer) == first)
        }
        reducer.finish()
        #expect(!ChatLiveTurnState(reducer: reducer).isStreaming)
        #expect(ChatLiveTurnState(reducer: reducer) != first)
    }

    @Test func everyTokenAndStepIsADelta() {
        var reducer = StreamTurnReducer()
        var last = ChatLiveTurnDelta(reducer: reducer)
        for event in [StreamEventPayload(eventType: "text_delta", text: "a"),
                      StreamEventPayload(eventType: "text_delta", text: "b"),
                      StreamEventPayload(eventType: "thinking_start")] {
            reducer.apply(event)
            let next = ChatLiveTurnDelta(reducer: reducer)
            #expect(next != last)
            last = next
        }
    }

    @Test func measurementReusesHeightUntilInputsChange() {
        var cache = HCComposerTextMeasurement()
        let key = HCComposerTextMeasurement.Key(width: 300, text: "hi", lineHeight: 20)
        for _ in 0..<10 { #expect(cache.fittingHeight(for: key) { 36 } == 36) }
        #expect(cache.measureCount == 1)
        _ = cache.fittingHeight(for: .init(width: 300, text: "hi!", lineHeight: 20)) { 36 }
        _ = cache.fittingHeight(for: .init(width: 280, text: "hi", lineHeight: 20)) { 36 }
        #expect(cache.measureCount == 3)
        for i in 0..<10 { _ = cache.fittingHeight(for: .init(width: 300, text: "\(i)", lineHeight: 20)) { 20 } }
        _ = cache.fittingHeight(for: key) { 36 }
        #expect(cache.measureCount == 14)
        // Marked IME text is part of the field text, so composing re-measures.
        _ = cache.fittingHeight(for: .init(width: 300, text: "hi\u{4F60}", lineHeight: 20)) { 36 }
        _ = cache.fittingHeight(for: .init(width: 300, text: "hi", lineHeight: 20, font: "Other", pointSize: 17)) { 36 }
        #expect(cache.measureCount == 16)
    }

    @Test func resolveClampsToLineLimit() {
        let short = HCComposerTextMeasurement.resolve(fitting: 10, lineHeight: 20, minHeight: 36, lineLimit: 5)
        #expect(short.height == 36 && !short.scrolls)
        let tall = HCComposerTextMeasurement.resolve(fitting: 500, lineHeight: 20, minHeight: 36, lineLimit: 5)
        #expect(tall.height == 100 && tall.scrolls)
    }

    @Test func verticalInsetCentresOneLine() {
        #expect(HCComposerTextMeasurement.verticalInset(minHeight: 44, lineHeight: 20.3) == 11)
        #expect(HCComposerTextMeasurement.verticalInset(minHeight: 24, lineHeight: 30) == 0)
    }

    @Test func resolveIncludesInsetInMaxHeight() {
        let one = HCComposerTextMeasurement.resolve(fitting: 42, lineHeight: 20, minHeight: 44, lineLimit: 5, verticalInset: 12)
        #expect(one.height == 44 && !one.scrolls)
        let grown = HCComposerTextMeasurement.resolve(fitting: 104, lineHeight: 20, minHeight: 44, lineLimit: 5, verticalInset: 12)
        #expect(grown.height == 104 && !grown.scrolls)
        let tall = HCComposerTextMeasurement.resolve(fitting: 500, lineHeight: 20, minHeight: 44, lineLimit: 5, verticalInset: 12)
        #expect(tall.height == 124 && tall.scrolls)
    }

    @Test func conversationTapResignsComposer() {
        #expect(HCComposerFocusPolicy.resignsOnConversationTap(composerFocused: true, keyboardShown: false))
        #expect(HCComposerFocusPolicy.resignsOnConversationTap(composerFocused: false, keyboardShown: true))
        #expect(!HCComposerFocusPolicy.resignsOnConversationTap(composerFocused: false, keyboardShown: false))
        #expect(!HCComposerFocusPolicy.resignsOnConversationTap(composerFocused: true, keyboardShown: true, hardwareKeyboard: true))
    }

    @Test func measurementKeyDistinguishesInsets() {
        let a = HCComposerTextMeasurement.Key(width: 100, text: "x", lineHeight: 20, insets: [8, 0, 8, 0])
        let b = HCComposerTextMeasurement.Key(width: 100, text: "x", lineHeight: 20, insets: [4, 0, 4, 0])
        #expect(a != b)
    }

    #if canImport(UIKit)
    @MainActor @Test func tapYieldsToDoubleTapOnly() {
        let coordinator = ChatConversationTapResigner.Coordinator(resignIfNeeded: { true })
        let double = UITapGestureRecognizer(); double.numberOfTapsRequired = 2
        #expect(coordinator.gestureRecognizer(coordinator.recognizer, shouldRequireFailureOf: double))
        #expect(!coordinator.gestureRecognizer(coordinator.recognizer, shouldRequireFailureOf: UITapGestureRecognizer()))
        #expect(!coordinator.gestureRecognizer(coordinator.recognizer, shouldRequireFailureOf: UIPanGestureRecognizer()))
    }
    #endif

    #if canImport(UIKit)
    @MainActor @Test func tapRecognizerMovesAndUninstalls() {
        let coordinator = ChatConversationTapResigner.Coordinator(resignIfNeeded: { false })
        let first = UIScrollView(), second = UIScrollView()
        coordinator.install(on: first)
        coordinator.install(on: first)
        #expect(first.gestureRecognizers?.filter { $0 === coordinator.recognizer }.count == 1)
        coordinator.install(on: second)
        #expect(!(first.gestureRecognizers ?? []).contains { $0 === coordinator.recognizer })
        #expect(coordinator.recognizer.cancelsTouchesInView == false)
        coordinator.install(on: nil)
        #expect(!(second.gestureRecognizers ?? []).contains { $0 === coordinator.recognizer })
    }

    @MainActor @Test func tapResignsOnlyWhenAsked() {
        var allow = false, resigned = 0
        let coordinator = ChatConversationTapResigner.Coordinator(resignIfNeeded: { allow })
        coordinator.resignFirstResponder = { resigned += 1 }
        coordinator.tapped()
        #expect(resigned == 0)
        allow = true
        coordinator.tapped()
        #expect(resigned == 1)
    }
    #endif

    @Test func placeholderHidesForMarkedText() {
        #expect(HCComposerFocusPolicy.hidesPlaceholder(boundText: "", fieldText: "ni"))
        #expect(HCComposerFocusPolicy.hidesPlaceholder(boundText: "x", fieldText: nil))
        #expect(!HCComposerFocusPolicy.hidesPlaceholder(boundText: "", fieldText: ""))
    }

    @Test func focusSyncOnlyWhenOutOfStep() {
        #expect(!HCComposerFocusPolicy.needsSync(wantsFocus: true, isFirstResponder: true, inWindow: true, wantsScroll: nil, isScrollEnabled: false))
        #expect(HCComposerFocusPolicy.needsSync(wantsFocus: true, isFirstResponder: false, inWindow: true, wantsScroll: nil, isScrollEnabled: false))
        #expect(!HCComposerFocusPolicy.needsSync(wantsFocus: true, isFirstResponder: false, inWindow: false, wantsScroll: nil, isScrollEnabled: false))
        #expect(HCComposerFocusPolicy.needsSync(wantsFocus: false, isFirstResponder: true, inWindow: true, wantsScroll: nil, isScrollEnabled: false))
        #expect(HCComposerFocusPolicy.needsSync(wantsFocus: false, isFirstResponder: false, inWindow: true, wantsScroll: true, isScrollEnabled: false))
        #expect(!HCComposerFocusPolicy.needsSync(wantsFocus: false, isFirstResponder: false, inWindow: true, wantsScroll: false, isScrollEnabled: false))
    }

    @Test func scrollSampleReportsOnlyChangedParts() {
        let band = ChatFeatureView.VisibleBand(top: 0, bottom: 800, contentHeight: 4000)
        let base = ScrollSample(isContentUnderTopBar: false, band: band, bucket: nil)
        #expect(ScrollSample.changes(from: base, to: base).isEmpty)
        var moved = base
        moved.band = ChatFeatureView.VisibleBand(top: 4, bottom: 804, contentHeight: 4000)
        moved.isContentUnderTopBar = true
        #expect(ScrollSample.changes(from: base, to: moved) == [.underTopBar(true), .band(moved.band)])
    }
}
