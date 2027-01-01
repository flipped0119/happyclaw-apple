import Foundation
import Testing
@testable import HappyClawChatUI

@Suite("HCStreamPacer & Live Thinking Disclosure Policy")
struct HCStreamPacerTests {
    @Test("Typing holds 250ms throttle for 1.2s then immediately restores normal cadence")
    func typingHoldWindowThrottlesTo250ms() {
        var state = HCStreamPacerState()
        #expect(!state.isThrottled(at: 10.0))
        #expect(state.minimumRevealInterval(at: 10.0) == 0)

        state.noteTyping(at: 10.0)
        #expect(state.isTypingActive(at: 10.0))
        #expect(state.isTypingActive(at: 11.19))
        #expect(state.isThrottled(at: 11.19))
        #expect(state.minimumRevealInterval(at: 11.19) == 0.25)

        // Within 250ms of last publish -> blocked; at 250ms -> allowed
        #expect(!state.shouldPublish(at: 10.10, lastPublishAt: 10.0))
        #expect(!state.shouldPublish(at: 10.24, lastPublishAt: 10.0))
        #expect(state.shouldPublish(at: 10.25, lastPublishAt: 10.0))
        // First publish (lastPublishAt == nil) is never blocked
        #expect(state.shouldPublish(at: 10.01, lastPublishAt: nil))

        // At and after 1.2s -> typing hold expires
        #expect(!state.isTypingActive(at: 11.20))
        #expect(!state.isThrottled(at: 11.20))
        #expect(state.minimumRevealInterval(at: 11.20) == 0)
        #expect(state.shouldPublish(at: 11.21, lastPublishAt: 11.20))
    }

    @Test("Main-thread busy ratio applies 0.7 enter / 0.4 exit hysteresis")
    func busyRatioHysteresis() {
        var state = HCStreamPacerState()
        state.recordBusyRatio(0.65)
        #expect(!state.isMainThreadBusy)
        #expect(!state.isThrottled(at: 1.0))

        // Cross > 0.7 -> enter busy throttle
        state.recordBusyRatio(0.75)
        #expect(state.isMainThreadBusy)
        #expect(state.minimumRevealInterval(at: 1.0) == 0.25)

        // Drop to 0.55 (between 0.4 and 0.7) -> stays throttled (hysteresis)
        state.recordBusyRatio(0.55)
        #expect(state.isMainThreadBusy)
        state.recordBusyRatio(0.40)
        #expect(state.isMainThreadBusy)

        // Drop below 0.4 -> exits busy throttle
        state.recordBusyRatio(0.39)
        #expect(!state.isMainThreadBusy)
        #expect(state.minimumRevealInterval(at: 1.0) == 0)

        // Non-finite samples are safely ignored
        state.recordBusyRatio(.nan)
        state.recordBusyRatio(.infinity)
        #expect(!state.isMainThreadBusy)
    }

    @Test("RunLoop wake/sleep transitions accumulate busy ratio across sampleWindow")
    func runLoopTransitionsDriveBusyState() {
        var state = HCStreamPacerState()
        // Busy 0.24s, idle 0.06s -> ratio = 0.80 > 0.7 -> enters busy
        state.recordRunLoopTransition(enteringSleep: false, at: 1.00) // wake
        state.recordRunLoopTransition(enteringSleep: true, at: 1.24)  // sleep after 0.24s busy
        state.recordRunLoopTransition(enteringSleep: false, at: 1.30) // wake after 0.06s idle -> total 0.30 >= 0.25
        #expect(state.isMainThreadBusy)
        #expect(state.lastBusyRatio >= 0.79)

        // Busy 0.05s, idle 0.25s -> ratio = 0.167 < 0.4 -> exits busy
        state.recordRunLoopTransition(enteringSleep: true, at: 1.35)  // 0.05s busy
        state.recordRunLoopTransition(enteringSleep: false, at: 1.60) // 0.25s idle -> total 0.30 >= 0.25
        #expect(!state.isMainThreadBusy)
        #expect(state.lastBusyRatio < 0.4)
    }

    @Test("StreamRevealDriver honors HCStreamPacer 250ms throttle while typing and releases RunLoop monitor on finish")
    @MainActor
    func streamRevealDriverRespectsPacerAndMonitorLifecycle() {
        let pacer = HCStreamPacer()
        let driver = StreamRevealDriver(pacer: pacer)
        #expect(!pacer.isMonitoringRunLoop)

        // Start streaming at t = 100.0 and let initial words publish at 100.05
        let sample = "One two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen"
        driver.receive(sample, revealing: true, at: 100.0)
        #expect(driver.isTicking)
        #expect(pacer.isMonitoringRunLoop)
        driver.step(at: 100.05)
        let afterInitial = driver.shown
        #expect(!afterInitial.isEmpty)

        // User starts typing -> throttles ticks inside 250ms of last publish (100.05)
        pacer.noteTyping(at: 100.05)
        driver.step(at: 100.15)
        #expect(driver.shown == afterInitial) // blocked by 250ms throttle (0.10s < 0.25s)

        // At 100.31s (0.26s >= 0.25s) -> allowed to advance
        driver.step(at: 100.31)
        #expect(driver.shown.count > afterInitial.count)

        // Finish NEVER drops tail characters and immediately releases RunLoop monitor
        driver.finish(at: 100.35)
        #expect(driver.shown == sample)
        #expect(!driver.isTicking)
        #expect(!pacer.isMonitoringRunLoop)
    }

    @Test("Thinking disclosure shows live 2-3 line tail while thinking, auto-folds on answer text, and honors manual toggle")
    func thinkingDisclosureModeAndTailPreview() {
        // Active thinking with text and no answer -> live tail preview
        #expect(
            HCThinkingDisclosurePolicy.resolveMode(
                isThinkingActive: true,
                hasThinkingText: true,
                hasAnswerText: false,
                manualOverride: nil
            ) == .tailPreview
        )

        // Answer text starts -> auto-folds to 1-line collapsed header
        #expect(
            HCThinkingDisclosurePolicy.resolveMode(
                isThinkingActive: true,
                hasThinkingText: true,
                hasAnswerText: true,
                manualOverride: nil
            ) == .collapsed
        )

        // Thinking finished -> auto-folds to 1-line collapsed header
        #expect(
            HCThinkingDisclosurePolicy.resolveMode(
                isThinkingActive: false,
                hasThinkingText: true,
                hasAnswerText: false,
                manualOverride: nil
            ) == .collapsed
        )

        // Tapping tail preview expands full thinking; tapping expanded collapses manually even while thinking
        let afterFirstTap = HCThinkingDisclosurePolicy.nextOverride(afterTapping: .tailPreview)
        #expect(afterFirstTap == .expanded)
        #expect(
            HCThinkingDisclosurePolicy.resolveMode(
                isThinkingActive: true,
                hasThinkingText: true,
                hasAnswerText: true,
                manualOverride: afterFirstTap
            ) == .expanded
        )

        let afterSecondTap = HCThinkingDisclosurePolicy.nextOverride(afterTapping: .expanded)
        #expect(afterSecondTap == .collapsed)
        #expect(
            HCThinkingDisclosurePolicy.resolveMode(
                isThinkingActive: true,
                hasThinkingText: true,
                hasAnswerText: false,
                manualOverride: afterSecondTap
            ) == .collapsed
        )

        // Tail preview extracts only the most recent 3 non-empty lines
        let multiLine = """
        Line 1 old reasoning
        Line 2 intermediate check

        Line 3 checking layout
        Line 4 verifying widths
        Line 5 final decision
        """
        let tail = HCThinkingDisclosurePolicy.tailPreviewText(from: multiLine, maxLines: 3)
        #expect(tail == "Line 3 checking layout\nLine 4 verifying widths\nLine 5 final decision")
        #expect(HCThinkingDisclosurePolicy.tailPreviewText(from: "   \n  ").isEmpty)

        // Large history backward scan extracts trailing lines cleanly and respects maxCharacters
        let hugeHistory = (1 ... 2_000).map { "Reasoning step \($0)" }.joined(separator: "\n")
        let hugeTail = HCThinkingDisclosurePolicy.tailPreviewText(from: hugeHistory, maxLines: 3)
        #expect(hugeTail == "Reasoning step 1998\nReasoning step 1999\nReasoning step 2000")
    }

    @Test("Dropping an active StreamRevealDriver without calling stop() deterministically releases pacer monitor")
    @MainActor
    func driverDeinitReleasesPacerMonitorWithoutStop() {
        let pacer = HCStreamPacer()
        #expect(!pacer.isMonitoringRunLoop)

        do {
            let driver = StreamRevealDriver(pacer: pacer)
            driver.receive("Streaming words that never had stop called before teardown", revealing: true, at: 10.0)
            #expect(driver.isTicking)
            #expect(pacer.isMonitoringRunLoop)
        }

        // Deterministic RAII lease releases on MainActor immediately during deinit without waiting for a frame.
        #expect(!pacer.isMonitoringRunLoop)
    }

    @Test("StreamRevealDriver keeps RunLoop monitor and adaptive batching active beyond StreamReveal.revealUpTo until finish")
    @MainActor
    func driverThrottlesOversizedRepliesBeyondRevealUpTo() {
        let pacer = HCStreamPacer()
        let driver = StreamRevealDriver(pacer: pacer)
        let base = String(repeating: "a", count: 33_000)

        pacer.recordBusyRatio(0.85)
        #expect(pacer.state.isMainThreadBusy)

        driver.receive(base, revealing: true, at: 50.0)
        #expect(driver.shown == base)
        #expect(driver.isLongTextStreaming)
        // Monitor stays attached and busy history is NOT wiped after crossing 32KB.
        #expect(pacer.isMonitoringRunLoop)
        #expect(pacer.state.isMainThreadBusy)

        // While user is typing, an update within 250ms must NOT bypass throttle even though reveal.caughtUp is true.
        pacer.noteTyping(at: 50.0)
        let next = base + " tail"
        driver.receive(next, revealing: true, at: 50.10)
        #expect(driver.shown == base)
        #expect(driver.isTicking)

        // Once 250ms passes, tick flushes the buffered tail and stops the display-link ticker,
        // while keeping the RunLoop monitor alive for the remainder of the >32KB stream.
        driver.step(at: 50.26)
        #expect(driver.shown == next)
        #expect(!driver.isTicking)
        #expect(pacer.isMonitoringRunLoop)
        #expect(pacer.state.isMainThreadBusy)

        // Even when not typing and not busy, >32KB replies still batch under `longTextBatchInterval` (120ms).
        pacer.recordBusyRatio(0.1)
        let third = next + " more"
        driver.receive(third, revealing: true, at: 52.00)
        #expect(driver.shown == third)
        let fourth = third + " fast"
        driver.receive(fourth, revealing: true, at: 52.05)
        #expect(driver.shown == third) // batched (< 120ms)
        #expect(driver.isTicking)
        driver.step(at: 52.13)
        #expect(driver.shown == fourth)
        #expect(!driver.isTicking)
        #expect(pacer.isMonitoringRunLoop)

        // Only finish() releases the RunLoop monitor.
        driver.finish(at: 52.20)
        #expect(!pacer.isMonitoringRunLoop)
    }

    @Test("HCStreamingInkRevealPolicy bounds animated tail to tailCharacterSpan and settles oversized bursts immediately")
    func streamingInkPolicyBoundsPerFrameWork() {
        // Normal incremental delta -> strictly capped at tailCharacterSpan (20 chars).
        let range = HCStreamingInkRevealPolicy.fadeTailRange(
            totalUTF16Length: 180,
            previousUTF16Length: 120,
            progress: 0.25
        )
        #expect(range == NSRange(location: 160, length: HCStreamingInkRevealPolicy.tailCharacterSpan))

        // Oversized burst (> maxAnimatedDeltaUTF16) settles immediately with no per-frame fade.
        #expect(HCStreamingInkRevealPolicy.shouldSettleImmediately(totalUTF16Length: 2_000, previousUTF16Length: 100))
        #expect(HCStreamingInkRevealPolicy.fadeTailRange(totalUTF16Length: 2_000, previousUTF16Length: 100, progress: 0.1) == nil)

        // Oversized single paragraph (> maxAnimatedTotalUTF16) also settles immediately even for tiny deltas.
        #expect(HCStreamingInkRevealPolicy.shouldSettleImmediately(totalUTF16Length: 5_000, previousUTF16Length: 4_995))
        #expect(HCStreamingInkRevealPolicy.fadeTailRange(totalUTF16Length: 5_000, previousUTF16Length: 4_995, progress: 0.1) == nil)

        // Settled progress (1.0) returns nil.
        #expect(HCStreamingInkRevealPolicy.fadeTailRange(totalUTF16Length: 100, previousUTF16Length: 90, progress: 1.0) == nil)
    }
}
