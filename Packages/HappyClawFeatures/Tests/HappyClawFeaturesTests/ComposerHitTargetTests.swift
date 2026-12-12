import Testing
import SwiftUI
@testable import HappyClawFeatures

@Suite("Composer hit targets and footer fog")
struct ComposerHitTargetTests {
    @Test func composerControlsMeetMinimumHitTarget() {
        #expect(HCComposerHitTarget.visual + 2 * HCComposerHitTarget.outset == 44)
        #expect(HCComposerHitTarget.minimum >= 44)
    }

    @Test func footerFogIsMonotonicAndEndsOpaque() {
        let stops = HCFooterFog.stops
        #expect(stops.first == 0)
        #expect(stops.last == 1)
        #expect(zip(stops, stops.dropFirst()).allSatisfy { $0 <= $1 })
    }
}

@Suite("Session row typography")
struct SessionRowTypographyTests {
    @Test func titleWrapsAtAccessibilitySizes() {
        #expect(SessionRowTypography.titleLineLimit(.large) == 1)
        #expect(SessionRowTypography.titleLineLimit(.accessibility3) == 2)
    }
}
