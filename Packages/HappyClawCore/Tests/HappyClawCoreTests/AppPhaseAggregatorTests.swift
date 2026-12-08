import Foundation
import Testing
@testable import HappyClawCore

@Suite("AppPhaseAggregator")
struct AppPhaseAggregatorTests {
    @Test("An inactive bounce never produces a transition")
    func inactiveBounce() {
        var aggregator = HCAppPhaseAggregator()
        let scene = UUID()
        #expect(aggregator.update(scene: scene, phase: .active) == nil)
        #expect(aggregator.update(scene: scene, phase: .inactive) == nil)
        #expect(aggregator.update(scene: scene, phase: .active) == nil)
        #expect(!aggregator.isSuspended)
    }

    @Test("Background then active suspends and resumes once")
    func backgroundTrip() {
        var aggregator = HCAppPhaseAggregator()
        let scene = UUID()
        aggregator.update(scene: scene, phase: .active)
        #expect(aggregator.update(scene: scene, phase: .inactive) == nil)
        #expect(aggregator.update(scene: scene, phase: .background) == .suspended)
        #expect(aggregator.update(scene: scene, phase: .background) == nil)
        #expect(aggregator.update(scene: scene, phase: .inactive) == nil)
        #expect(aggregator.update(scene: scene, phase: .active) == .resumed)
        #expect(aggregator.update(scene: scene, phase: .active) == nil)
    }

    @Test("One window in the background while another is active is not a suspension")
    func mixedScenes() {
        var aggregator = HCAppPhaseAggregator()
        let a = UUID(), b = UUID()
        aggregator.update(scene: a, phase: .active)
        aggregator.update(scene: b, phase: .active)
        #expect(aggregator.update(scene: a, phase: .background) == nil)
        #expect(aggregator.update(scene: a, phase: .active) == nil)
    }

    @Test("All windows in the background suspend; the first one back resumes")
    func allBackground() {
        var aggregator = HCAppPhaseAggregator()
        let a = UUID(), b = UUID()
        aggregator.update(scene: a, phase: .active)
        aggregator.update(scene: b, phase: .active)
        #expect(aggregator.update(scene: a, phase: .background) == nil)
        #expect(aggregator.update(scene: b, phase: .background) == .suspended)
        #expect(aggregator.update(scene: b, phase: .active) == .resumed)
        #expect(aggregator.update(scene: a, phase: .active) == nil)
    }

    @Test("Removing the last scene suspends; removing an unknown scene does nothing")
    func removal() {
        var aggregator = HCAppPhaseAggregator()
        let a = UUID(), b = UUID()
        aggregator.update(scene: a, phase: .active)
        aggregator.update(scene: b, phase: .background)
        #expect(aggregator.remove(scene: UUID()) == nil)
        #expect(aggregator.remove(scene: a) == .suspended)
        #expect(aggregator.sceneCount == 1)
        #expect(aggregator.remove(scene: b) == nil)
        let c = UUID()
        #expect(aggregator.update(scene: c, phase: .active) == .resumed)
    }

    @Test("A launch straight into the background suspends, then resumes on activation")
    func launchInBackground() {
        var aggregator = HCAppPhaseAggregator()
        let scene = UUID()
        #expect(aggregator.update(scene: scene, phase: .background) == .suspended)
        #expect(aggregator.update(scene: scene, phase: .active) == .resumed)
    }
}
