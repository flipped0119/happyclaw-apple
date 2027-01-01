import CoreGraphics
import Foundation

/// Platform-neutral hinge status mirrored from iOS 27.1+ `UIHinge.Status`.
public enum HCDuoHingeStatus: String, Equatable, Hashable, Sendable, Codable, CaseIterable {
    case unknown
    case closed
    case partiallyOpen
    case fullyOpen

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

/// Snapshot of a foldable device's physical hinge state and current opening angle in radians.
public struct HCDuoHingeState: Equatable, Hashable, Sendable {
    public let status: HCDuoHingeStatus
    /// Physical hinge opening angle in radians (`0` = closed, `π` = flat 180°), or `nil` when unavailable.
    public let angleRadians: Double?

    public static let unavailable = HCDuoHingeState(status: .unknown, angleRadians: nil)

    public init(status: HCDuoHingeStatus = .unknown, angleRadians: Double? = nil) {
        self.status = status
        if let angleRadians, angleRadians.isFinite {
            self.angleRadians = angleRadians
        } else {
            self.angleRadians = nil
        }
    }

    /// Convenience angle converted to degrees (`0°...180°`), or `nil` when `angleRadians` is absent.
    public var angleDegrees: Double? {
        angleRadians.map { $0 * 180.0 / .pi }
    }
}

/// Symmetric safe margins around the physical hinge crease when a foldable is in Book Posture.
public struct HCDuoCreaseInsets: Equatable, Hashable, Sendable {
    public let primaryTrailing: CGFloat
    public let secondaryLeading: CGFloat

    public static let zero = HCDuoCreaseInsets(primaryTrailing: 0, secondaryLeading: 0)

    public init(primaryTrailing: CGFloat, secondaryLeading: CGFloat) {
        self.primaryTrailing = primaryTrailing.isFinite ? max(0, primaryTrailing) : 0
        self.secondaryLeading = secondaryLeading.isFinite ? max(0, secondaryLeading) : 0
    }
}

/// Pure-value policy governing iPhone Duo hinge angle blur, Book Posture detection,
/// and physical crease safe margins (zero SwiftUI/UIKit dependencies).
public enum HCDuoFoldPosturePolicy: Sendable {
    /// Peak blur radius (pt) applied during active folding motion transitions.
    public static let maxFoldTransitionBlurRadius: CGFloat = 6

    /// Minimum hinge angle change (radians, ~2.0°) required to suppress handheld micro-jitter.
    public static let hingeAngleDeadzoneRadians: Double = 0.035

    /// Minimum angular speed (rad/s, ~14°/s) before active fold-transition blur engages.
    public static let foldBlurMinAngularVelocityRadPerSec: Double = 0.25

    /// Angular speed (rad/s, ~92°/s) at which fold-transition blur reaches its spatial envelope peak.
    public static let foldBlurPeakAngularVelocityRadPerSec: Double = 1.6

    /// Maximum sample interval (seconds) considered part of one continuous folding motion.
    public static let foldBlurMaxSampleIntervalSeconds: Double = 0.6

    /// Standard safe inset (pt) applied on each side of the physical hinge in Book Posture.
    public static let standardCreaseInset: CGFloat = 12

    /// Tighter safe inset (pt) for narrower book-mode containers (< 720pt wide).
    public static let compactCreaseInset: CGFloat = 8

    /// Container width threshold separating compact vs. standard crease insets.
    public static let standardCreaseWidthThreshold: CGFloat = 720

    /// Debug-only environment variable enabling simulated Book Posture on simulators.
    public static let bookPostureDevEnvKey = "HAPPYCLAW_DEV_DUO_BOOK"

    /// Computes the continuous fold-transition blur radius in `0...6pt` from the hinge angle and status.
    ///
    /// - Flat (`180°` / `.fullyOpen`), closed (`0°` / `.closed`), or `.unknown` always produce `0pt`.
    /// - When `.partiallyOpen` with a finite angle in `(0, π)`, produces a smooth symmetric linear tent
    ///   peaking at `6pt` at `90°` (`π/2`) and tapering cleanly to `0pt` at `0°` and `180°`.
    /// - Always returns `0pt` when either `reduceMotion` or `reduceTransparency` is enabled.
    public static func foldTransitionBlurRadius(
        angleRadians: Double?,
        status: HCDuoHingeStatus,
        reduceMotion: Bool,
        reduceTransparency: Bool
    ) -> CGFloat {
        guard !reduceMotion,
              !reduceTransparency,
              status == .partiallyOpen,
              let angleRadians,
              angleRadians.isFinite else {
            return 0
        }
        let clamped = min(max(angleRadians, 0), Double.pi)
        let normalized = clamped / Double.pi
        let distanceFromMidpoint = abs(normalized - 0.5) * 2.0
        let intensity = min(max(1.0 - distanceFromMidpoint, 0.0), 1.0)
        return CGFloat(intensity) * maxFoldTransitionBlurRadius
    }

    /// Convenience overload reading `status` and `angleRadians` from `HCDuoHingeState`.
    public static func foldTransitionBlurRadius(
        hingeState: HCDuoHingeState,
        reduceMotion: Bool,
        reduceTransparency: Bool
    ) -> CGFloat {
        foldTransitionBlurRadius(
            angleRadians: hingeState.angleRadians,
            status: hingeState.status,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency
        )
    }

    /// Suppresses sub-threshold handheld hinge jitter (`< 0.035 rad`, ~2°) while always forwarding
    /// status transitions (`.fullyOpen` / `.partiallyOpen` / `.closed` / `.unknown`) and angle availability changes.
    public static func shouldReportHingeChange(
        from previous: HCDuoHingeState?,
        to next: HCDuoHingeState,
        deadzoneRadians: Double = hingeAngleDeadzoneRadians
    ) -> Bool {
        guard let previous else { return true }
        if previous.status != next.status { return true }
        switch (previous.angleRadians, next.angleRadians) {
        case (nil, nil):
            return false
        case (nil, _), (_, nil):
            return true
        case let (prevAngle?, nextAngle?):
            let threshold = deadzoneRadians.isFinite ? max(0, deadzoneRadians) : hingeAngleDeadzoneRadians
            return abs(nextAngle - prevAngle) >= threshold
        }
    }

    /// Velocity-gated fold-transition blur so holding a Duo stationary in Book Posture never stays blurred.
    ///
    /// Returns `0pt` when `reduceMotion` / `reduceTransparency` is enabled, when `current.status != .partiallyOpen`,
    /// when angular displacement is inside `hingeAngleDeadzoneRadians`, when `elapsedSeconds` is outside
    /// `(0, foldBlurMaxSampleIntervalSeconds]`, or when angular velocity is below `foldBlurMinAngularVelocityRadPerSec`.
    public static func motionFoldTransitionBlurRadius(
        previous: HCDuoHingeState?,
        current: HCDuoHingeState,
        elapsedSeconds: Double,
        reduceMotion: Bool,
        reduceTransparency: Bool
    ) -> CGFloat {
        guard !reduceMotion,
              !reduceTransparency,
              current.status == .partiallyOpen,
              let prevAngle = previous?.angleRadians,
              let currAngle = current.angleRadians,
              prevAngle.isFinite,
              currAngle.isFinite,
              elapsedSeconds.isFinite,
              elapsedSeconds > 0,
              elapsedSeconds <= foldBlurMaxSampleIntervalSeconds else {
            return 0
        }
        let delta = abs(currAngle - prevAngle)
        guard delta >= hingeAngleDeadzoneRadians else {
            return 0
        }
        let angularVelocity = delta / elapsedSeconds
        guard angularVelocity >= foldBlurMinAngularVelocityRadPerSec else {
            return 0
        }
        let velocitySpan = max(foldBlurPeakAngularVelocityRadPerSec - foldBlurMinAngularVelocityRadPerSec, 0.001)
        let velocityFactor = min(max((angularVelocity - foldBlurMinAngularVelocityRadPerSec) / velocitySpan, 0), 1)
        let spatialEnvelope = foldTransitionBlurRadius(
            angleRadians: currAngle,
            status: current.status,
            reduceMotion: false,
            reduceTransparency: false
        )
        return spatialEnvelope * CGFloat(velocityFactor)
    }

    /// Determines whether the foldable should present Book Posture (physical crease split).
    ///
    /// Requires a regular, landscape/wide window (`width >= height`) AND either a `.partiallyOpen`
    /// physical hinge or an active debug override (`forcedBookOverride`).
    public static func isBookPosture(
        isRegularWidth: Bool,
        width: CGFloat,
        height: CGFloat,
        hingeState: HCDuoHingeState,
        forcedBookOverride: Bool = false
    ) -> Bool {
        guard isRegularWidth,
              width.isFinite,
              height.isFinite,
              width > 0,
              height > 0,
              width >= height else {
            return false
        }
        return isBookPosture(
            isWideRegular: true,
            hingeState: hingeState,
            forcedBookOverride: forcedBookOverride
        )
    }

    /// Determines Book Posture when the caller has already quantized wide-regular window posture.
    public static func isBookPosture(
        isWideRegular: Bool,
        hingeState: HCDuoHingeState,
        forcedBookOverride: Bool = false
    ) -> Bool {
        guard isWideRegular else { return false }
        return hingeState.status == .partiallyOpen || forcedBookOverride
    }

    /// Reads the `HAPPYCLAW_DEV_DUO_BOOK` debug override from the provided environment dictionary.
    /// Always returns `false` in Release builds unless `allowDebugOverride` is explicitly enabled in tests.
    public static func isForcedBookModeEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        #if DEBUG
        return parseForcedBookEnv(environment)
        #else
        return false
        #endif
    }

    /// Pure parser for the debug Book Posture environment flag (deterministic across build configs).
    public static func parseForcedBookEnv(_ environment: [String: String]) -> Bool {
        guard let raw = environment[bookPostureDevEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        let lowered = raw.lowercased()
        return lowered != "0" && lowered != "false" && lowered != "no" && lowered != "off"
    }

    /// Safe horizontal insets beside the physical hinge crease when Book Posture is active.
    public static func creaseInsets(
        isBookPosture: Bool,
        containerWidth: CGFloat
    ) -> HCDuoCreaseInsets {
        guard isBookPosture,
              containerWidth.isFinite,
              containerWidth > 0 else {
            return .zero
        }
        let inset = containerWidth >= standardCreaseWidthThreshold
            ? standardCreaseInset
            : compactCreaseInset
        return HCDuoCreaseInsets(primaryTrailing: inset, secondaryLeading: inset)
    }

    /// Defers Book Posture container swaps while an active modal presentation (such as a file
    /// preview editor or full-page composer sheet) is mounted below the posture branch, preventing
    /// incidental hinge adjustments from forcibly dismissing unsaved edits.
    public static func resolvedBookPosture(
        wantsBookPosture: Bool,
        currentBookPosture: Bool,
        hasActiveModalPresentation: Bool
    ) -> Bool {
        hasActiveModalPresentation ? currentBookPosture : wantsBookPosture
    }
}
