import SwiftUI
import Testing
import HappyClawCore
@testable import HappyClawDesignSystem

@Suite("RFC-0003 HIG polish")
struct RFC0003HIGPolishTests {
    @Test("Ambient animations run only when requested, active and Reduce Motion is off")
    func ambientGate() {
        #expect(HCAmbientAnimationGate.shouldAnimate(isActive: true, reduceMotion: false, scenePhase: .active))
        #expect(!HCAmbientAnimationGate.shouldAnimate(isActive: false, reduceMotion: false, scenePhase: .active))
        #expect(!HCAmbientAnimationGate.shouldAnimate(isActive: true, reduceMotion: true, scenePhase: .active))
        #expect(!HCAmbientAnimationGate.shouldAnimate(isActive: true, reduceMotion: false, scenePhase: .inactive))
        #expect(!HCAmbientAnimationGate.shouldAnimate(isActive: true, reduceMotion: false, scenePhase: .background))
    }

    @Test("Small brand marks skip the offscreen shadow")
    func brandMarkShadowThreshold() {
        #expect(HCBrandMark.shadowMinimumSize == 40)
    }
}
