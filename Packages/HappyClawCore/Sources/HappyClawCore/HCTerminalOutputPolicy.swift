import Foundation

public enum HCTerminalOutputPolicy {
    public static let quietOutputThresholdSeconds: TimeInterval = 60
    public static let followBottomThresholdPt: Double = 32
    public static let maxSanitizedInputBytes: Int = 512 * 1024

    public static func formatQuietDuration(quietSeconds: TimeInterval) -> String? {
        guard quietSeconds.isFinite, quietSeconds >= quietOutputThresholdSeconds else { return nil }
        if quietSeconds < 3600 { return "已静默 \(Int(quietSeconds / 60))m" }
        if quietSeconds < 86400 { return "已静默 \(Int(quietSeconds / 3600))h" }
        return String(format: "已静默 %.0fd", floor(quietSeconds / 86400))
    }
}

public struct HCTerminalFollowState: Equatable, Sendable {
    public private(set) var isFollowingBottom = true
    public private(set) var distanceFromBottomPt: Double = 0
    public private(set) var lastOutputText: String?
    public private(set) var lastOutputChangedAt: Date?
    public private(set) var isManualRefreshing = false

    public init() {}

    public mutating func scroll(distanceFromBottomPt distance: Double, userInitiated: Bool = true) {
        guard distance.isFinite else { return }
        distanceFromBottomPt = max(0, distance)
        // Output growth can move the bottom before the scroll view applies its new anchor.
        if distanceFromBottomPt < HCTerminalOutputPolicy.followBottomThresholdPt {
            isFollowingBottom = true
        } else if userInitiated {
            isFollowingBottom = false
        }
    }

    public mutating func jumpToBottom() { scroll(distanceFromBottomPt: 0) }

    public mutating func observe(_ output: HCTerminalSanitizedOutput, at date: Date) {
        guard lastOutputText != output.text else { return }
        lastOutputText = output.text
        lastOutputChangedAt = date
    }

    public mutating func beginRefresh(manual: Bool) {
        isManualRefreshing = manual
    }

    public mutating func finishRefresh() { isManualRefreshing = false }
}
