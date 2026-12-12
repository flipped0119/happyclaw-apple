import Testing
@testable import HappyClawFeatures

struct MessageCacheWritePolicyTests {
    @Test func firstWriteUsesTheShortDelay() {
        #expect(MessageCacheWritePolicy.wait(since: nil, now: .now, delay: .milliseconds(450)) == .milliseconds(450))
    }

    @Test func writeSoonAfterTheLastOneWaitsOutTheGap() {
        let now = ContinuousClock.Instant.now
        let wait = MessageCacheWritePolicy.wait(since: now - .seconds(10), now: now, delay: .milliseconds(450))
        #expect(wait == .seconds(50))
    }

    @Test func writeAfterAQuietPeriodUsesTheShortDelay() {
        let now = ContinuousClock.Instant.now
        let wait = MessageCacheWritePolicy.wait(since: now - .seconds(120), now: now, delay: .milliseconds(450))
        #expect(wait == .milliseconds(450))
    }
}
