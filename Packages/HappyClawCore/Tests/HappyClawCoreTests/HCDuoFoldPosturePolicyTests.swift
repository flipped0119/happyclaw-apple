import CoreGraphics
import Foundation
import HappyClawCore
import Testing

@Suite("HCDuoFoldPosturePolicy")
struct HCDuoFoldPosturePolicyTests {
    // MARK: - Hinge State Sanitization

    @Test("HCDuoHingeState sanitizes non-finite angles and converts finite radians to degrees")
    func hingeStateSanitizationAndDegrees() {
        #expect(HCDuoHingeState.unavailable == HCDuoHingeState(status: .unknown, angleRadians: nil))
        #expect(HCDuoHingeState(status: .partiallyOpen, angleRadians: .nan).angleRadians == nil)
        #expect(HCDuoHingeState(status: .partiallyOpen, angleRadians: .infinity).angleRadians == nil)
        #expect(HCDuoHingeState(status: .partiallyOpen, angleRadians: -.infinity).angleRadians == nil)

        let rightAngle = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)
        #expect(abs((rightAngle.angleDegrees ?? 0) - 90.0) < 0.001)

        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)
        #expect(abs((flat.angleDegrees ?? 0) - 180.0) < 0.001)

        // Forward-compatible Codable decoding falls back to `.unknown` on unrecognized future raw values.
        let decodedUnknown = try? JSONDecoder().decode(HCDuoHingeStatus.self, from: Data("\"tentMode\"".utf8))
        #expect(decodedUnknown == .unknown)
        let decodedPartial = try? JSONDecoder().decode(HCDuoHingeStatus.self, from: Data("\"partiallyOpen\"".utf8))
        #expect(decodedPartial == .partiallyOpen)
    }

    // MARK: - Continuous Fold Transition Blur

    @Test("Fold transition blur is 0pt when flat (180°), closed (0°), unknown, or angle is absent")
    func foldBlurZeroAtTerminalPostures() {
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                angleRadians: .pi,
                status: .fullyOpen,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                angleRadians: .pi,
                status: .partiallyOpen,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                angleRadians: 0,
                status: .closed,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                angleRadians: 0,
                status: .partiallyOpen,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                angleRadians: .pi / 2,
                status: .unknown,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                angleRadians: nil,
                status: .partiallyOpen,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                angleRadians: .nan,
                status: .partiallyOpen,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
    }

    @Test("Fold transition blur ramps smoothly and linearly in 0...6pt across partially-open angles")
    func foldBlurSmoothLinearCurve() {
        let quarter = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: .pi / 4,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        let half = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: .pi / 2,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        let threeQuarter = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: 3 * .pi / 4,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        let belowZero = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: -0.5,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        let aboveFlat = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: .pi + 0.5,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )

        #expect(abs(quarter - 3.0) < 0.001)
        #expect(abs(half - HCDuoFoldPosturePolicy.maxFoldTransitionBlurRadius) < 0.001)
        #expect(abs(threeQuarter - 3.0) < 0.001)
        #expect(belowZero == 0)
        #expect(aboveFlat == 0)

        // Monotonic rise from 0 to pi/2 and monotonic fall from pi/2 to pi.
        let r30 = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: .pi / 6,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        let r60 = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: .pi / 3,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        let r120 = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: 2 * .pi / 3,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        let r150 = HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            angleRadians: 5 * .pi / 6,
            status: .partiallyOpen,
            reduceMotion: false,
            reduceTransparency: false
        )
        #expect(r30 > 0 && r30 < r60 && r60 < half)
        #expect(half > r120 && r120 > r150 && r150 > 0)
    }

    @Test("Fold transition blur degrades to 0pt under Reduce Motion or Reduce Transparency")
    func foldBlurRespectsAccessibilitySettings() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)

        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                hingeState: halfOpen,
                reduceMotion: true,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                hingeState: halfOpen,
                reduceMotion: false,
                reduceTransparency: true
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
                hingeState: halfOpen,
                reduceMotion: true,
                reduceTransparency: true
            ) == 0
        )
    }

    // MARK: - Book Posture Detection & Safe Crease Insets

    @Test("Book Posture activates only on regular wide windows when partially open or debug-overridden")
    func bookPostureDetectionBoundaries() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: 2.0)
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)
        let closed = HCDuoHingeState(status: .closed, angleRadians: 0)

        #expect(
            HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 960,
                height: 700,
                hingeState: halfOpen
            )
        )
        #expect(
            HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 760,
                height: 760,
                hingeState: halfOpen
            )
        )
        // Tall portrait regular or compact display must not enter Book Posture.
        #expect(
            !HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 700,
                height: 960,
                hingeState: halfOpen
            )
        )
        #expect(
            !HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: false,
                width: 960,
                height: 700,
                hingeState: halfOpen
            )
        )
        // Non-finite or degenerate dimensions.
        #expect(
            !HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: .nan,
                height: 700,
                hingeState: halfOpen
            )
        )
        #expect(
            !HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 0,
                height: 0,
                hingeState: halfOpen
            )
        )
        // Flat / closed hinges do not enter Book Posture unless forcedBookOverride is enabled.
        #expect(
            !HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 960,
                height: 700,
                hingeState: flat
            )
        )
        #expect(
            !HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 960,
                height: 700,
                hingeState: closed
            )
        )
        #expect(
            HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 960,
                height: 700,
                hingeState: flat,
                forcedBookOverride: true
            )
        )
        #expect(
            !HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: false,
                width: 960,
                height: 700,
                hingeState: flat,
                forcedBookOverride: true
            )
        )
    }

    @Test("Debug environment parser handles truthy and falsy HAPPYCLAW_DEV_DUO_BOOK values")
    func parseForcedBookEnvValues() {
        let key = HCDuoFoldPosturePolicy.bookPostureDevEnvKey
        #expect(HCDuoFoldPosturePolicy.parseForcedBookEnv([key: "1"]))
        #expect(HCDuoFoldPosturePolicy.parseForcedBookEnv([key: "true"]))
        #expect(HCDuoFoldPosturePolicy.parseForcedBookEnv([key: "YES"]))
        #expect(!HCDuoFoldPosturePolicy.parseForcedBookEnv([:]))
        #expect(!HCDuoFoldPosturePolicy.parseForcedBookEnv([key: ""]))
        #expect(!HCDuoFoldPosturePolicy.parseForcedBookEnv([key: "   "]))
        #expect(!HCDuoFoldPosturePolicy.parseForcedBookEnv([key: "0"]))
        #expect(!HCDuoFoldPosturePolicy.parseForcedBookEnv([key: "false"]))
        #expect(!HCDuoFoldPosturePolicy.parseForcedBookEnv([key: "OFF"]))
    }

    @Test("Safe crease insets scale with width in Book Posture and return zero otherwise")
    func creaseInsetsPolicy() {
        #expect(HCDuoFoldPosturePolicy.creaseInsets(isBookPosture: false, containerWidth: 960) == .zero)
        #expect(HCDuoFoldPosturePolicy.creaseInsets(isBookPosture: true, containerWidth: 0) == .zero)
        #expect(HCDuoFoldPosturePolicy.creaseInsets(isBookPosture: true, containerWidth: .nan) == .zero)

        let wideInsets = HCDuoFoldPosturePolicy.creaseInsets(isBookPosture: true, containerWidth: 960)
        #expect(wideInsets.primaryTrailing == HCDuoFoldPosturePolicy.standardCreaseInset)
        #expect(wideInsets.secondaryLeading == HCDuoFoldPosturePolicy.standardCreaseInset)

        let narrowInsets = HCDuoFoldPosturePolicy.creaseInsets(isBookPosture: true, containerWidth: 680)
        #expect(narrowInsets.primaryTrailing == HCDuoFoldPosturePolicy.compactCreaseInset)
        #expect(narrowInsets.secondaryLeading == HCDuoFoldPosturePolicy.compactCreaseInset)
    }

    @Test("Book Posture container swap defers while a modal editor is presented and reconciles upon dismissal")
    func bookPostureDefersDuringActiveModalPresentation() {
        // Active modal editor holds current flat posture when hinge enters half-open.
        #expect(
            !HCDuoFoldPosturePolicy.resolvedBookPosture(
                wantsBookPosture: true,
                currentBookPosture: false,
                hasActiveModalPresentation: true
            )
        )
        // Active modal editor holds current Book Posture when hinge unfolds flat.
        #expect(
            HCDuoFoldPosturePolicy.resolvedBookPosture(
                wantsBookPosture: false,
                currentBookPosture: true,
                hasActiveModalPresentation: true
            )
        )
        // Once modal dismisses, posture reconciles immediately to the desired hinge state.
        #expect(
            HCDuoFoldPosturePolicy.resolvedBookPosture(
                wantsBookPosture: true,
                currentBookPosture: false,
                hasActiveModalPresentation: false
            )
        )
        #expect(
            !HCDuoFoldPosturePolicy.resolvedBookPosture(
                wantsBookPosture: false,
                currentBookPosture: true,
                hasActiveModalPresentation: false
            )
        )
    }

    // MARK: - Hinge Deadzone & Angular Velocity Blur (FLP-492 / D2-03)

    @Test("Hinge deadzone suppresses micro-jitter below 0.035 rad while forwarding status changes and real motion")
    func hingeDeadzoneSuppressesMicroJitter() {
        let steady = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)
        // Initial sample is always reported.
        #expect(HCDuoFoldPosturePolicy.shouldReportHingeChange(from: nil, to: steady))

        // Handheld micro-jitter (< 0.035 rad) with unchanged status is filtered out.
        let microJitter = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 + 0.02)
        #expect(!HCDuoFoldPosturePolicy.shouldReportHingeChange(from: steady, to: microJitter))

        // Meaningful hinge movement (>= 0.035 rad) passes through.
        let realMove = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 + 0.04)
        #expect(HCDuoFoldPosturePolicy.shouldReportHingeChange(from: steady, to: realMove))

        // Status transitions always pass through even with tiny angle delta.
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi / 2 + 0.001)
        #expect(HCDuoFoldPosturePolicy.shouldReportHingeChange(from: steady, to: flat))

        // Nil-angle transitions pass through once, repeated nil with same status does not.
        let missing = HCDuoHingeState(status: .unknown, angleRadians: nil)
        #expect(!HCDuoFoldPosturePolicy.shouldReportHingeChange(from: missing, to: missing))
        #expect(HCDuoFoldPosturePolicy.shouldReportHingeChange(from: steady, to: HCDuoHingeState(status: .partiallyOpen, angleRadians: nil)))
    }

    @Test("Motion fold blur stays 0pt for stationary/micro-jitter/slow drift and ramps on active folding velocity")
    func motionFoldBlurTracksAngularVelocity() {
        let mid = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)

        // Stationary or micro-jitter inside 0.035 rad deadzone never blurs.
        #expect(
            HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
                previous: mid,
                current: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 + 0.02),
                elapsedSeconds: 0.05,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )

        // Slow handheld drift (0.04 rad over 0.4s = 0.1 rad/s < 0.25 rad/s) stays sharp at 0pt.
        #expect(
            HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
                previous: mid,
                current: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 + 0.04),
                elapsedSeconds: 0.4,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )

        // Stale sample gap (> 0.6s) after resting stays 0pt.
        #expect(
            HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
                previous: mid,
                current: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 + 0.4),
                elapsedSeconds: 1.0,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )

        // Active folding motion (0.15 rad in 0.15s = 1.0 rad/s) produces smooth intermediate blur.
        let moderate = HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
            previous: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 - 0.15),
            current: mid,
            elapsedSeconds: 0.15,
            reduceMotion: false,
            reduceTransparency: false
        )
        // Fast folding (>= 1.6 rad/s at 90°) reaches maxFoldTransitionBlurRadius (6pt).
        let fast = HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
            previous: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 - 0.35),
            current: mid,
            elapsedSeconds: 0.15,
            reduceMotion: false,
            reduceTransparency: false
        )
        #expect(moderate > 0 && moderate < fast)
        #expect(abs(fast - HCDuoFoldPosturePolicy.maxFoldTransitionBlurRadius) < 0.001)

        // Reduce Motion / Reduce Transparency / flat status still force 0pt even at high velocity.
        #expect(
            HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
                previous: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2 - 0.35),
                current: mid,
                elapsedSeconds: 0.15,
                reduceMotion: true,
                reduceTransparency: false
            ) == 0
        )
        #expect(
            HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
                previous: HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi - 0.4),
                current: HCDuoHingeState(status: .fullyOpen, angleRadians: .pi),
                elapsedSeconds: 0.15,
                reduceMotion: false,
                reduceTransparency: false
            ) == 0
        )
    }
}
