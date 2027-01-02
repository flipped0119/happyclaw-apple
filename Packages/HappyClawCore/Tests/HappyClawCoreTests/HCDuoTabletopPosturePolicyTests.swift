import CoreGraphics
import Foundation
import HappyClawCore
import Testing

@Suite("HCDuoTabletopPosturePolicy")
struct HCDuoTabletopPosturePolicyTests {
    @Test("Portrait half-fold activates Tabletop Posture on unfolded regular windows only")
    func portraitHalfFoldActivatesTabletopPosture() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)

        #expect(
            HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: false
            )
        )
        // Compact outer display never enters Tabletop Posture even if partially open or overridden.
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: false,
                width: 466,
                height: 678,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: false
            )
        )
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: false,
                width: 466,
                height: 678,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: true
            )
        )
        // Invalid or zero geometry fails closed.
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: .nan,
                height: 951,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: false
            )
        )
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 0,
                height: 951,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: false
            )
        )
    }

    @Test("Landscape and square half-fold yield exclusively to Book Posture with zero conflict")
    func landscapeHalfFoldNeverConflictsWithBookPosture() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: 1.9)

        // Landscape unfolded Duo (951x669) belongs to Book Posture, not Tabletop Posture.
        #expect(
            HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 951,
                height: 669,
                hingeState: halfOpen
            )
        )
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 951,
                height: 669,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: false
            )
        )
        // Even with forced tabletop override, wide landscape must never hijack Book Posture.
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 951,
                height: 669,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: true
            )
        )
        // Square boundary (width == height) belongs to Book Posture (width >= height), not Tabletop.
        #expect(
            HCDuoFoldPosturePolicy.isBookPosture(
                isRegularWidth: true,
                width: 760,
                height: 760,
                hingeState: halfOpen
            )
        )
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 760,
                height: 760,
                hingeState: halfOpen,
                hasActiveModal: false,
                forcedTabletopOverride: false
            )
        )
        // Explicit shell Book Posture lock strictly blocks Tabletop even on portrait dimensions.
        #expect(
            !HCDuoTabletopPosturePolicy.wantsTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: halfOpen,
                isBookPostureActive: true,
                forcedTabletopOverride: true
            )
        )
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: halfOpen,
                hasActiveModal: false,
                currentTabletopPosture: false,
                isBookPostureActive: true,
                forcedTabletopOverride: true
            )
        )
        // Active Book Posture overrides modal/scroll deferral so Book and Tabletop can NEVER coexist.
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: halfOpen,
                hasActiveModal: true,
                currentTabletopPosture: true,
                isBookPostureActive: true,
                forcedTabletopOverride: true
            )
        )

        // Mutual exclusion invariant across representative regular sizes.
        let sizes: [(CGFloat, CGFloat)] = [(669, 951), (951, 669), (760, 760), (820, 1180), (1180, 820)]
        for (w, h) in sizes {
            let book = HCDuoFoldPosturePolicy.isBookPosture(isRegularWidth: true, width: w, height: h, hingeState: halfOpen)
            let tabletop = HCDuoTabletopPosturePolicy.wantsTabletopPosture(isRegularWidth: true, width: w, height: h, hingeState: halfOpen)
            #expect(!(book && tabletop), "Book and Tabletop must be mutually exclusive for \(w)x\(h)")
            #expect(book != tabletop, "Unfolded half-open \(w)x\(h) should select exactly one posture")
        }
    }

    @Test("Flat, closed, and unknown hinge states keep Tabletop Posture disabled unless debug-overridden")
    func flatClosedAndUnknownHingesDisableTabletopPosture() {
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)
        let closed = HCDuoHingeState(status: .closed, angleRadians: 0)
        let unknown = HCDuoHingeState.unavailable

        for state in [flat, closed, unknown] {
            #expect(
                !HCDuoTabletopPosturePolicy.isTabletopPosture(
                    isRegularWidth: true,
                    width: 669,
                    height: 951,
                    hingeState: state,
                    hasActiveModal: false,
                    forcedTabletopOverride: false
                )
            )
            #expect(
                HCDuoTabletopPosturePolicy.isTabletopPosture(
                    isRegularWidth: true,
                    width: 669,
                    height: 951,
                    hingeState: state,
                    hasActiveModal: false,
                    forcedTabletopOverride: true
                )
            )
        }
    }

    @Test("Horizontal crease safe insets scale cleanly between 8pt and 12pt and sanitize invalid heights")
    func horizontalCreaseSafeInsets() {
        #expect(HCDuoTabletopPosturePolicy.creaseInsets(isTabletopPosture: false, containerHeight: 951) == .zero)
        #expect(HCDuoTabletopPosturePolicy.creaseInsets(containerHeight: 0) == .zero)
        #expect(HCDuoTabletopPosturePolicy.creaseInsets(containerHeight: -100) == .zero)
        #expect(HCDuoTabletopPosturePolicy.creaseInsets(containerHeight: .nan) == .zero)

        let standard = HCDuoTabletopPosturePolicy.creaseInsets(containerHeight: 951)
        #expect(standard.primaryBottom == HCDuoTabletopPosturePolicy.standardCreaseInset)
        #expect(standard.secondaryTop == HCDuoTabletopPosturePolicy.standardCreaseInset)
        #expect(standard.primaryBottom == 12 && standard.secondaryTop == 12)

        let threshold = HCDuoTabletopPosturePolicy.creaseInsets(containerHeight: 720)
        #expect(threshold.primaryBottom == 12 && threshold.secondaryTop == 12)

        let compact = HCDuoTabletopPosturePolicy.creaseInsets(containerHeight: 680)
        #expect(compact.primaryBottom == HCDuoTabletopPosturePolicy.compactCreaseInset)
        #expect(compact.secondaryTop == HCDuoTabletopPosturePolicy.compactCreaseInset)
        #expect(compact.primaryBottom == 8 && compact.secondaryTop == 8)

        let sanitized = HCDuoTabletopCreaseInsets(primaryBottom: -5, secondaryTop: .infinity)
        #expect(sanitized == .zero)
    }

    @Test("Debug override parser handles truthy/falsy values and Release builds always disable the flag")
    func debugOverrideParsingAndReleaseGate() {
        let key = HCDuoTabletopPosturePolicy.tabletopPostureDevEnvKey
        #expect(key == "HAPPYCLAW_DEV_DUO_TABLETOP")
        #expect(HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "1"]))
        #expect(HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "true"]))
        #expect(HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "YES"]))
        #expect(!HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([:]))
        #expect(!HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: ""]))
        #expect(!HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "   "]))
        #expect(!HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "0"]))
        #expect(!HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "false"]))
        #expect(!HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "NO"]))
        #expect(!HCDuoTabletopPosturePolicy.parseForcedTabletopEnv([key: "off"]))

        #if DEBUG
        #expect(HCDuoTabletopPosturePolicy.isForcedTabletopModeEnabled(environment: [key: "1"]))
        #expect(!HCDuoTabletopPosturePolicy.isForcedTabletopModeEnabled(environment: [key: "0"]))
        #else
        #expect(!HCDuoTabletopPosturePolicy.isForcedTabletopModeEnabled(environment: [key: "1"]))
        #endif
    }

    @Test("Active modal presentations preserve current posture without abrupt transitions")
    func modalProtectionHoldsCurrentPostureUntilDismissal() {
        let halfOpen = HCDuoHingeState(status: .partiallyOpen, angleRadians: .pi / 2)
        let flat = HCDuoHingeState(status: .fullyOpen, angleRadians: .pi)

        // Modal open while flat: bending hinge does NOT abruptly swap into Tabletop Posture.
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: halfOpen,
                hasActiveModal: true,
                currentTabletopPosture: false,
                forcedTabletopOverride: false
            )
        )
        // Modal open while already in Tabletop Posture: unfolding flat holds Tabletop until modal closes.
        #expect(
            HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: flat,
                hasActiveModal: true,
                currentTabletopPosture: true,
                forcedTabletopOverride: false
            )
        )
        // Once modal closes, posture reconciles immediately in both directions.
        #expect(
            HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: halfOpen,
                hasActiveModal: false,
                currentTabletopPosture: false,
                forcedTabletopOverride: false
            )
        )
        #expect(
            !HCDuoTabletopPosturePolicy.isTabletopPosture(
                isRegularWidth: true,
                width: 669,
                height: 951,
                hingeState: flat,
                hasActiveModal: false,
                currentTabletopPosture: true,
                forcedTabletopOverride: false
            )
        )
    }
}
