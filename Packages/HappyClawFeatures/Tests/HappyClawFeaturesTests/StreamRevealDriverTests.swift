import Foundation
import HappyClawChatUI
import QuartzCore
import Testing
@testable import HappyClawFeatures

@Suite("Stream reveal ticking")
@MainActor
struct StreamRevealDriverTests {
    @Test("The elapsed timer never starts in the future")
    func intervalClampsFutureStart() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(HCElapsedTimerLabel.interval(startedAt: now.addingTimeInterval(30), now: now).lowerBound == now)
        let past = now.addingTimeInterval(-12)
        #expect(HCElapsedTimerLabel.interval(startedAt: past, now: now).lowerBound == past)
    }

    @Test("The driver ticks only while arrived text is hidden, and stops on finish")
    func driverStopsOnFinish() {
        let driver = StreamRevealDriver()
        driver.receive("Hello there, this reply is still", revealing: true)
        #expect(driver.isTicking)
        driver.finish()
        #expect(!driver.isTicking)
        #expect(driver.shown == "Hello there, this reply is still")
    }

    @Test("Text shown at once (no reveal) needs no frames")
    func noRevealNoTicking() {
        let driver = StreamRevealDriver()
        driver.receive("Already settled text", revealing: false)
        #expect(!driver.isTicking)
        #expect(driver.shown == "Already settled text")
    }

    @Test("A ticker whose owner is gone stops itself")
    func tickerStopsWhenCallbackDeclines() {
        var calls = 0
        let ticker = StreamFrameTicker { _ in
            calls += 1
            return calls < 2
        }
        #expect(ticker.isRunning)
        ticker.frame(at: 1)
        #expect(ticker.isRunning)
        ticker.frame(at: 2)
        #expect(!ticker.isRunning)
        #expect(calls == 2)
    }
}
