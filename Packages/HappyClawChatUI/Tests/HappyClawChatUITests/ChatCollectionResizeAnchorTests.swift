import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawChatUI

#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

@Suite("FLP-526 ChatCollection ResizeAnchor & >64KiB Long Code Viewport Slicing")
struct ChatCollectionResizeAnchorTests {
    // MARK: - HCResizeAnchor Size Tracking & Item Key Round-Trip

    @Test("HCResizeAnchor.noteSize tracks width and height changes, locks original target for 1.5s, and cancels cleanly")
    func resizeAnchorTracksWidthAndHeightChangesAndRoundTripsItemKeys() {
        var anchor = HCResizeAnchor()

        // Seed initial viewport size without opening a stabilization window.
        let seeded = anchor.noteSize(CGSize(width: 430, height: 932), at: 1.0) { .bottom(distance: 0) }
        #expect(!seeded)
        #expect(anchor.lastWidth == 430)
        #expect(anchor.lastHeight == 932)
        #expect(!anchor.isStabilizing(at: 1.0))

        // Height-only change (e.g. Duo posture/split resize) opens the 1.5s stabilization window.
        let heightChanged = anchor.noteSize(CGSize(width: 430, height: 678), at: 2.0) {
            .row(id: ChatCollectionItemID.message("m-42").resizeAnchorKey, offsetFromTop: 18)
        }
        #expect(heightChanged)
        #expect(anchor.isStabilizing(at: 2.0))
        #expect(anchor.shouldSuppressBucketReport(at: 3.49))
        #expect(!anchor.shouldSuppressBucketReport(at: 3.50))

        // Subsequent width change during settling extends deadline without overwriting initial anchor.
        let widthChanged = anchor.noteSize(CGSize(width: 951, height: 669), at: 2.5) {
            .row(id: ChatCollectionItemID.message("m-drifted").resizeAnchorKey, offsetFromTop: 200)
        }
        #expect(widthChanged)
        #expect(anchor.lockedTarget == .row(id: "m:m-42", offsetFromTop: 18))
        #expect(anchor.windowDeadline == 4.0)

        // Cancel immediately clears stabilization while preserving last known dimensions.
        anchor.cancel()
        #expect(!anchor.isStabilizing(at: 2.6))
        #expect(anchor.lastWidth == 951)
        #expect(anchor.lastHeight == 669)

        // Round-trip ChatCollectionItemID resizeAnchorKey encoding.
        let samples: [ChatCollectionItemID] = [
            .loading, .emptyState, .loadOlder,
            .message("msg:with:colons"),
            .messagePart("msg:with:colons", 3),
            .liveNotice, .liveTurn, .errorBanner,
        ]
        for sample in samples {
            #expect(ChatCollectionItemID(resizeAnchorKey: sample.resizeAnchorKey) == sample)
        }
    }

    // MARK: - >64 KiB Unchunked Long Code Viewport Slicing

    @Test("HCLongCodeSlicePlan slices >64 KiB Swift code into bounded <=16 KiB slices and highlights every slice")
    func longCodeOver64KiBSlicesLosslesslyAndHighlightsEverySlice() {
        let singleLine = "func computeValue(_ input: Int) -> String { let result = input + 42; return \"value-\\(result)\" } // comment"
        let lineCount = 800
        let bigSwiftCode = Array(repeating: singleLine, count: lineCount).joined(separator: "\n")

        #expect(bigSwiftCode.utf8.count > HCSyntaxHighlighter.maxHighlightBytes)
        #expect(HCLongCodeSlicePlan.shouldSlice(bigSwiftCode))
        // Monolithic tokenizer refuses >64 KiB directly, proving slicing is required.
        #expect(HCSyntaxHighlighter.tokenize(bigSwiftCode, language: "swift").isEmpty)

        let slices = HCLongCodeSlicePlan.slices(for: bigSwiftCode)
        #expect(slices.count >= 6)
        #expect(HCLongCodeSlicePlan.reconstruct(slices) == bigSwiftCode)

        for slice in slices {
            #expect(slice.utf8ByteCount <= HCLongCodeSlicePlan.maxSliceBytes)
            #expect(slice.utf8ByteCount <= HCSyntaxHighlighter.maxHighlightBytes)
            #expect(slice.lineCount <= HCLongCodeSlicePlan.defaultLinesPerSlice)
            // Every slice produces real syntax tokens instead of dropping highlighting.
            let tokens = HCSyntaxHighlighter.tokenize(slice.text, language: "swift")
            #expect(!tokens.isEmpty)
            let highlighted = HCLongCodeSlicePlan.highlightSlice(slice, language: "swift", isDark: false)
            #expect(String(highlighted.value.characters) == slice.text)
        }
    }

    @Test("HCLongCodeSlicePlan safely splits a >64 KiB single-line minified blob along character boundaries")
    func longCodeSingleLineMinifiedBlobStaysBoundedPerSlice() {
        let unit = "const x=42;function f(a){return \"hello\"+a;}"
        let minified = String(repeating: unit, count: 2_000) // ~86 KiB single line
        #expect(minified.utf8.count > HCSyntaxHighlighter.maxHighlightBytes)

        let slices = HCLongCodeSlicePlan.slices(for: minified)
        #expect(slices.count >= 5)
        for slice in slices {
            #expect(slice.utf8ByteCount <= HCLongCodeSlicePlan.maxSliceBytes)
            #expect(!HCSyntaxHighlighter.tokenize(slice.text, language: "typescript").isEmpty)
        }
        #expect(HCLongCodeSlicePlan.reconstruct(slices) == minified)
    }

    @Test("HCLongCodeSlicePlan splits an oversized single Unicode grapheme cluster safely along scalar boundaries")
    func longCodeOversizedSingleGraphemeClusterSplitsOnUnicodeScalars() {
        // One base scalar + 35,000 combining acute accents (U+0301, 2 UTF-8 bytes each) = >70 KiB in a SINGLE Swift Character.
        let combiningMarks = String(repeating: "\u{0301}", count: 35_000)
        let giantGrapheme = "a" + combiningMarks
        #expect(giantGrapheme.count == 1)
        #expect(giantGrapheme.utf8.count > HCSyntaxHighlighter.maxHighlightBytes)

        let slices = HCLongCodeSlicePlan.slices(for: giantGrapheme)
        #expect(slices.count >= 5)
        for slice in slices {
            #expect(slice.utf8ByteCount > 0)
            #expect(slice.utf8ByteCount <= HCLongCodeSlicePlan.maxSliceBytes)
            #expect(slice.utf8ByteCount <= HCSyntaxHighlighter.maxHighlightBytes)
        }
        #expect(HCLongCodeSlicePlan.reconstruct(slices) == giantGrapheme)
    }

    @Test("HCLongCodeSlicePlan preserves exact mixed LF and CRLF bytes across slice boundaries")
    func longCodePreservesExactMixedLFAndCRLFBytes() {
        var mixed = ""
        for i in 0..<260 {
            let line = "let row_\(i) = \"payload_\(String(repeating: "x", count: 280))\""
            mixed.append(line)
            if i < 259 {
                mixed.append(i.isMultiple(of: 2) ? "\r\n" : "\n")
            }
        }
        #expect(mixed.utf8.count > HCSyntaxHighlighter.maxHighlightBytes)

        let slices = HCLongCodeSlicePlan.slices(for: mixed)
        #expect(slices.count >= 4)
        #expect(slices.contains { $0.trailingSeparator == "\r\n" })
        for slice in slices {
            #expect(slice.utf8ByteCount <= HCLongCodeSlicePlan.maxSliceBytes)
        }
        let reconstructed = HCLongCodeSlicePlan.reconstruct(slices)
        #expect(Array(reconstructed.utf8) == Array(mixed.utf8))
    }

    #if canImport(UIKit)
    private final class MutableNow: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval
        init(_ initial: TimeInterval) { self.current = initial }
        func read() -> TimeInterval { lock.withLock { current } }
        func set(_ value: TimeInterval) { lock.withLock { current = value } }
    }

    @Test("iOS ChatCollectionListCoordinator suppresses transient bucket reports during 1.5s resize window and cancels on user drag or fresh session")
    @MainActor
    func iosChatCollectionResizeAnchorSuppressesBucketsAndCancelsOnDragAndFreshSession() {
        let nowBox = MutableNow(100.0)
        let coordinator = ChatCollectionListCoordinator(now: { nowBox.read() })
        let adapter = CollectionChatViewportAdapter()
        var reportedBuckets: [HCChatScrollPolicy.BottomBucket] = []

        coordinator.callbacks = ChatCollectionCallbacks(
            scrollPhaseChanged: { _, _ in },
            bucketChanged: { reportedBuckets.append($0) },
            contentUnderTopBarChanged: { _ in },
            loadOlderBecameVisible: {},
            isFollowingBottom: { false },
            resignComposerOnTap: { false }
        )

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 800))
        let view = ChatMessageCollectionView(frame: window.bounds, collectionViewLayout: ChatCollectionList.makeLayout())
        window.addSubview(view)
        coordinator.attach(view, adapter: adapter)

        // Seed initial size
        let seeded = view.resizeAnchor.noteSize(CGSize(width: 420, height: 800), at: nowBox.read()) {
            .row(id: ChatCollectionItemID.message("m1").resizeAnchorKey, offsetFromTop: 0)
        }
        #expect(!seeded)

        // Resize triggers 1.5s stabilization window locking pre-resize anchor
        nowBox.set(101.0)
        let opened = view.resizeAnchor.noteSize(CGSize(width: 900, height: 660), at: nowBox.read()) {
            .row(id: ChatCollectionItemID.message("m1").resizeAnchorKey, offsetFromTop: 12)
        }
        #expect(opened)
        #expect(view.resizeAnchor.shouldSuppressBucketReport(at: 102.0))
        #expect(reportedBuckets.isEmpty)

        // User drag immediately cancels resize anchor
        coordinator.scrollViewWillBeginDragging(view)
        #expect(!view.resizeAnchor.isStabilizing(at: 102.0))
        #expect(view.resizeAnchor.lockedTarget == nil)

        // Re-open window and verify programmatic scroll cancels it
        nowBox.set(103.0)
        _ = view.resizeAnchor.noteSize(CGSize(width: 420, height: 800), at: nowBox.read()) {
            .bottom(distance: 0)
        }
        #expect(view.resizeAnchor.isStabilizing(at: 103.5))
        adapter.scrollToBottom(animated: false)
        #expect(!view.resizeAnchor.isStabilizing(at: 103.5))

        coordinator.detach()
    }
    #endif
}
