import CoreGraphics
import Foundation
import HappyClawCore
import Testing

@Suite("HCSidebarInteractiveDragPolicy")
struct HCSidebarInteractiveDragPolicyTests {
    private let policy = HCSidebarInteractiveDragPolicy()

    // MARK: - Drag Sampling, Progressive Blur, and Arm/Disarm Threshold

    @Test("Closing drag tracks line, ramps progressive blur 0...5pt, arms below 180pt, and disarms on pullback")
    func closingDragSamplingAndPullbackCancel() {
        // Resting at startWidth (280pt): 0 blur, unarmed.
        let rest = policy.sample(startWidth: 280, dx: 0, opening: false)
        #expect(rest.line == 280)
        #expect(rest.blurRadius == 0)
        #expect(!rest.collapseArmed)
        #expect(rest.scrimAlpha == 0)

        // Halfway above collapse threshold (200pt): progressive blur rises, still unarmed.
        let above = policy.sample(startWidth: 280, dx: -80, opening: false)
        #expect(above.line == 200)
        #expect(above.blurRadius > 0 && above.blurRadius < policy.maxBlurRadius)
        #expect(!above.collapseArmed)
        #expect(above.scrimAlpha == 0)

        // Boundary at exactly 180pt remains unarmed.
        let atThreshold = policy.sample(startWidth: 280, dx: -100, opening: false)
        #expect(atThreshold.line == 180)
        #expect(!atThreshold.collapseArmed)
        #expect(atThreshold.scrimAlpha == 0)
        #expect(atThreshold.blurRadius > above.blurRadius)

        // Crossing below 180pt (179pt) arms collapse scrim.
        let armed = policy.sample(startWidth: 280, dx: -101, opening: false)
        #expect(armed.line == 179)
        #expect(armed.collapseArmed)
        #expect(armed.scrimAlpha == policy.armedScrimAlpha)
        #expect(armed.blurRadius > atThreshold.blurRadius)

        // Clamped at collapsed railWidth (56pt) reaches max blur (5pt).
        let squeezed = policy.sample(startWidth: 280, dx: -500, opening: false)
        #expect(squeezed.line == 56)
        #expect(abs(squeezed.blurRadius - 5.0) < 0.001)
        #expect(squeezed.collapseArmed)
        #expect(squeezed.scrimAlpha == policy.armedScrimAlpha)

        // Pulling back >= 180pt cancels armed state cleanly.
        let cancelled = policy.sample(startWidth: 280, dx: -90, opening: false)
        #expect(cancelled.line == 190)
        #expect(!cancelled.collapseArmed)
        #expect(cancelled.scrimAlpha == 0)

        // Widening rightward clamps to maxWidth (340pt) with 0 blur.
        let widened = policy.sample(startWidth: 280, dx: 200, opening: false)
        #expect(widened.line == 340)
        #expect(widened.blurRadius == 0)
        #expect(!widened.collapseArmed)
    }

    @Test("Reduce Transparency disables progressive blur without affecting collapse threshold")
    func reduceTransparencyZerosBlur() {
        let sample = policy.sample(startWidth: 280, dx: -150, opening: false, reduceTransparency: true)
        #expect(sample.line == 130)
        #expect(sample.blurRadius == 0)
        #expect(sample.collapseArmed)
        #expect(sample.scrimAlpha == policy.armedScrimAlpha)
    }

    @Test("Non-finite startWidth and dx inputs fall back safely")
    func nonFiniteInputsSafe() {
        let sample = policy.sample(startWidth: .nan, dx: .infinity, opening: false)
        #expect(sample.line == policy.defaultWidth)
        #expect(sample.blurRadius == 0)
        #expect(!sample.collapseArmed)
    }

    // MARK: - Release & Fling Outcomes (Closing)

    @Test("Closing release below 180pt or leftward fling velocity < -450 collapses to landingLine 56")
    func closingOutcomeThresholdsAndFling() {
        // Slow release below threshold collapses.
        #expect(policy.outcome(line: 179, velocity: 0, opening: false, beside: true) == .collapse(landingLine: 56))
        // Slow release at threshold stays open and clamps up to minWidth (220).
        #expect(policy.outcome(line: 180, velocity: 0, opening: false, beside: true) == .resize(width: 220))
        // Slow release inside range rounds & preserves width.
        #expect(policy.outcome(line: 263.4, velocity: 0, opening: false, beside: true) == .resize(width: 263))
        // Slow release past max clamps to maxWidth (340).
        #expect(policy.outcome(line: 390, velocity: 0, opening: false, beside: true) == .resize(width: 340))
        // Fast leftward fling (< -450) collapses even when still above 180pt.
        #expect(policy.outcome(line: 260, velocity: -451, opening: false, beside: true) == .collapse(landingLine: 56))
        // Velocity exactly -450 is not strictly < -450, so release above threshold stays open.
        #expect(policy.outcome(line: 260, velocity: -450, opening: false, beside: true) == .resize(width: 260))

        // Overlay mode (!beside): fast rightward fling keeps open even below threshold.
        #expect(policy.outcome(line: 140, velocity: 520, opening: false, beside: false) == .resize(width: 220))
        #expect(policy.outcome(line: 250, velocity: -520, opening: false, beside: false) == .collapse(landingLine: 56))
    }

    // MARK: - Leading-Edge Opening Drag & Outcomes

    @Test("Opening from collapsed rail de-blurs smoothly and settles open past midpoint or rightward fling")
    func openingFromCollapsedRail() {
        // At rail origin: no blur, never collapse-armed.
        let origin = policy.sample(startWidth: 280, dx: 0, opening: true)
        #expect(origin.line == 56)
        #expect(origin.blurRadius == 0)
        #expect(!origin.collapseArmed)

        // Pulling right partway: blur decreases as sidebar approaches defaultWidth (280pt).
        let early = policy.sample(startWidth: 280, dx: 60, opening: true)
        let late = policy.sample(startWidth: 280, dx: 180, opening: true)
        let full = policy.sample(startWidth: 280, dx: 240, opening: true)
        #expect(early.line == 116)
        #expect(late.line == 236)
        #expect(full.line == 296)
        #expect(early.blurRadius > late.blurRadius && late.blurRadius > 0)
        #expect(full.blurRadius == 0)
        #expect(!early.collapseArmed && !late.collapseArmed && !full.collapseArmed)

        // Midpoint between 56 and 280 is 168.
        #expect(policy.outcome(line: 160, velocity: 0, opening: true) == .collapse(landingLine: 56))
        #expect(policy.outcome(line: 175, velocity: 0, opening: true) == .resize(width: 280))
        #expect(policy.outcome(line: 310, velocity: 0, opening: true) == .resize(width: 310))

        // Fast rightward fling opens even before midpoint.
        #expect(policy.outcome(line: 90, velocity: 500, opening: true) == .resize(width: 280))
        // Fast leftward fling cancels open even past midpoint.
        #expect(policy.outcome(line: 220, velocity: -500, opening: true) == .collapse(landingLine: 56))
    }

    // MARK: - Container Sizing & Gesture Arbitration

    @Test("Container sizing preserves minimum detail width while respecting sidebar bounds")
    func containerBoundedPolicy() {
        let narrow = HCSidebarInteractiveDragPolicy.forContainer(width: 680)
        #expect(narrow.minWidth == 220)
        #expect(narrow.maxWidth == 280)

        let wide = HCSidebarInteractiveDragPolicy.forContainer(width: 1100)
        #expect(wide.maxWidth == 340)

        // When live UIKit sidebar width exceeds narrow container maxWidth, displacement still tracks
        // from actual startWidth so small leftward drags do not jump or prematurely arm collapse.
        let smallDrag = narrow.sample(startWidth: 320, dx: -100, opening: false)
        #expect(smallDrag.line == 220)
        #expect(!smallDrag.collapseArmed)
    }

    @Test("Gesture arbitration requires |dx| > |dy| * 1.5 and protects list row swipes & detail back-swipe")
    func gestureArbitrationProtectsScrollRowSwipesAndBackNav() {
        // Horizontal dominance gate (1.5x).
        #expect(HCSidebarInteractiveDragPolicy.isHorizontalDominant(dx: -160, dy: 100))
        #expect(!HCSidebarInteractiveDragPolicy.isHorizontalDominant(dx: -150, dy: 100))
        #expect(!HCSidebarInteractiveDragPolicy.isHorizontalDominant(dx: 0, dy: 0))
        #expect(!HCSidebarInteractiveDragPolicy.isHorizontalDominant(dx: -40, dy: 200))

        // Divider seam is narrowed to ±8pt (272...288 around 280pt) and NEVER hijacks swipeable rows.
        #expect(HCSidebarInteractiveDragPolicy.dividerGrabHalfWidth == 8)
        #expect(!policy.shouldBeginCloseDrag(startX: 280, currentSidebarWidth: 280, vx: -200, vy: 20, beside: true, isOverSwipeableRow: true))
        #expect(!policy.shouldBeginCloseDrag(startX: 274, currentSidebarWidth: 280, vx: -200, vy: 20, beside: true, isOverSwipeableRow: true))
        #expect(policy.shouldBeginCloseDrag(startX: 280, currentSidebarWidth: 280, vx: -200, vy: 20, beside: true, isOverSwipeableRow: false))
        #expect(policy.shouldBeginCloseDrag(startX: 288, currentSidebarWidth: 280, vx: 200, vy: 20, beside: true, isOverSwipeableRow: false))
        #expect(!policy.shouldBeginCloseDrag(startX: 289, currentSidebarWidth: 280, vx: 200, vy: 20, beside: true, isOverSwipeableRow: false))
        // Overlay mode disallows rightward close drag on divider.
        #expect(!policy.shouldBeginCloseDrag(startX: 280, currentSidebarWidth: 280, vx: 200, vy: 20, beside: false, isOverSwipeableRow: false))

        // Sidebar interior: non-row chrome allows leftward collapse, swipeable rows keep their own .swipeActions.
        #expect(policy.shouldBeginCloseDrag(startX: 120, currentSidebarWidth: 280, vx: -240, vy: 30, beside: true, isOverSwipeableRow: false))
        #expect(!policy.shouldBeginCloseDrag(startX: 120, currentSidebarWidth: 280, vx: -240, vy: 30, beside: true, isOverSwipeableRow: true))
        // Sidebar interior rejects rightward drag and detail-column drags outside divider seam.
        #expect(!policy.shouldBeginCloseDrag(startX: 120, currentSidebarWidth: 280, vx: 240, vy: 30, beside: true, isOverSwipeableRow: false))
        #expect(!policy.shouldBeginCloseDrag(startX: 400, currentSidebarWidth: 280, vx: -240, vy: 30, beside: true, isOverSwipeableRow: false))

        // Leading-edge open drag: tightened to rail + 12pt (68pt) or bare 28pt, rejected when detail can go back or inside horizontal scroll.
        #expect(policy.shouldBeginOpenDrag(startX: 60, vx: 220, vy: 20, hasLeadingRail: true, canGoBack: false))
        #expect(policy.shouldBeginOpenDrag(startX: 68, vx: 220, vy: 20, hasLeadingRail: true, canGoBack: false))
        #expect(!policy.shouldBeginOpenDrag(startX: 69, vx: 220, vy: 20, hasLeadingRail: true, canGoBack: false))
        #expect(!policy.shouldBeginOpenDrag(startX: 60, vx: 220, vy: 20, hasLeadingRail: true, canGoBack: true))
        #expect(!policy.shouldBeginOpenDrag(startX: 60, vx: -220, vy: 20, hasLeadingRail: true, canGoBack: false))
        #expect(!policy.shouldBeginOpenDrag(startX: 60, vx: 220, vy: 20, hasLeadingRail: true, canGoBack: false, isInsideHorizontalScrollContainer: true))
        #expect(policy.shouldBeginOpenDrag(startX: 28, vx: 220, vy: 20, hasLeadingRail: false, canGoBack: false))
        #expect(!policy.shouldBeginOpenDrag(startX: 30, vx: 220, vy: 20, hasLeadingRail: false, canGoBack: false))
    }

    @Test("Early touch gates reject non-hot-zones, swipeable rows, and nested horizontal scroll containers")
    func shouldReceiveEarlyTouchGates() {
        // Close touch: accepts sidebar chrome and ±8pt divider seam, rejects detail column, swipeable rows, and horizontal scrollers.
        #expect(policy.shouldReceiveCloseTouch(startX: 120, currentSidebarWidth: 280, isOverSwipeableRow: false))
        #expect(policy.shouldReceiveCloseTouch(startX: 288, currentSidebarWidth: 280, isOverSwipeableRow: false))
        #expect(!policy.shouldReceiveCloseTouch(startX: 289, currentSidebarWidth: 280, isOverSwipeableRow: false))
        #expect(!policy.shouldReceiveCloseTouch(startX: 276, currentSidebarWidth: 280, isOverSwipeableRow: true))
        #expect(!policy.shouldReceiveCloseTouch(startX: 120, currentSidebarWidth: 280, isOverSwipeableRow: false, isInsideHorizontalScrollContainer: true))
        #expect(!policy.shouldReceiveCloseTouch(startX: .nan, currentSidebarWidth: 280, isOverSwipeableRow: false))

        // Open touch: accepts tightened rail/edge zone, rejects detail content, back-navigable stacks, and horizontal scrollers.
        #expect(policy.shouldReceiveOpenTouch(startX: 56, hasLeadingRail: true, canGoBack: false))
        #expect(policy.shouldReceiveOpenTouch(startX: 68, hasLeadingRail: true, canGoBack: false))
        #expect(!policy.shouldReceiveOpenTouch(startX: 72, hasLeadingRail: true, canGoBack: false))
        #expect(!policy.shouldReceiveOpenTouch(startX: 24, hasLeadingRail: true, canGoBack: true))
        #expect(!policy.shouldReceiveOpenTouch(startX: 24, hasLeadingRail: true, canGoBack: false, isInsideHorizontalScrollContainer: true))
        #expect(policy.shouldReceiveOpenTouch(startX: 28, hasLeadingRail: false, canGoBack: false))
        #expect(!policy.shouldReceiveOpenTouch(startX: 29, hasLeadingRail: false, canGoBack: false))
    }
}
