import Testing
import HappyClawChatUI
import SwiftUI
@testable import HappyClawFeatures

@Suite("Composer hit targets and footer fog")
struct ComposerHitTargetTests {
    @Test func composerControlsMeetMinimumHitTarget() {
        #expect(HCComposerHitTarget.visual + 2 * HCComposerHitTarget.outset == 44)
        #expect(HCComposerHitTarget.minimum >= 44)
    }

    @Test func composerWellsFitInsideHitTargetsAndCard() {
        #expect(HCComposerMetrics.well <= HCComposerHitTarget.minimum)
        // The capsule is fully round: its corner radius covers half its resting height.
        #expect(HCComposerMetrics.radius * 2 >= HCComposerMetrics.capsuleFieldHeight + 2 * HCComposerMetrics.capsuleVerticalInset)
    }

    @Test func footerFogIsMonotonicAndEndsOpaque() {
        let stops = HCFooterFog.stops
        #expect(stops.count >= 7)
        #expect(stops.first == 0)
        #expect(stops.last == 1)
        #expect(zip(stops, stops.dropFirst()).allSatisfy { $0 <= $1 })

        let topStops = HCTopFog.stops
        #expect(topStops.count >= 7)
        #expect(topStops.first == 1)
        #expect(topStops.last == 0)
        #expect(zip(topStops, topStops.dropFirst()).allSatisfy { $0 >= $1 })
    }
}

@Suite("Session row typography")
struct SessionRowTypographyTests {
    @Test func titleWrapsAtAccessibilitySizes() {
        #expect(SessionRowTypography.titleLineLimit(.large) == 1)
        #expect(SessionRowTypography.titleLineLimit(.accessibility3) == 2)
    }
}
