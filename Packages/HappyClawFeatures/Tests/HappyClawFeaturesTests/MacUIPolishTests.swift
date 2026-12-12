import Testing
@testable import HappyClawFeatures

@Suite struct MacUIPolishTests {
    @Test func sessionCycleWrapsAround() {
        let ids = ["a", "b", "c"]
        #expect(HCSessionCycle.adjacent(in: ids, current: "c", offset: 1) == "a")
        #expect(HCSessionCycle.adjacent(in: ids, current: "a", offset: -1) == "c")
        #expect(HCSessionCycle.adjacent(in: ids, current: "b", offset: 1) == "c")
    }

    @Test func sessionCycleEdgeCases() {
        #expect(HCSessionCycle.adjacent(in: ["a"], current: "a", offset: 1) == nil)
        #expect(HCSessionCycle.adjacent(in: ["a", "b"], current: "a", offset: 0) == nil)
        #expect(HCSessionCycle.adjacent(in: ["a", "b"], current: "x", offset: 1) == "a")
        #expect(HCSessionCycle.adjacent(in: ["a", "b"], current: "x", offset: -1) == "b")
    }

    @Test func messageActionsHoverOnly() {
        #expect(HCMessageActionVisibility.isVisible(hoverOnly: false, isHovered: false, isFeedbackActive: false))
        #expect(!HCMessageActionVisibility.isVisible(hoverOnly: true, isHovered: false, isFeedbackActive: false))
        #expect(HCMessageActionVisibility.isVisible(hoverOnly: true, isHovered: true, isFeedbackActive: false))
        #expect(HCMessageActionVisibility.isVisible(hoverOnly: true, isHovered: false, isFeedbackActive: true))
    }

    @Test func partialCountsNote() {
        #expect(SessionStatusFilter.partialCountsNote(isPartial: false, filter: .all, showsTooltips: false) == nil)
        #expect(SessionStatusFilter.partialCountsNote(isPartial: true, filter: .all, showsTooltips: true) == nil)
        #expect(SessionStatusFilter.partialCountsNote(isPartial: true, filter: .all, showsTooltips: false) == nil)
        #expect(SessionStatusFilter.partialCountsNote(isPartial: true, filter: .running, showsTooltips: false) != nil)
    }
}
