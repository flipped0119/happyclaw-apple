import Foundation

/// Monotonic-clock gate that throttles secondary foreground housekeeping across brief app switches
/// and defers cold-start housekeeping past the first frame so launch and primary socket connect stay uncontended.
public struct HCForegroundRefreshGate: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case runNow
        case deferBy(Duration)
        case skip
    }

    public var initialDelay: Duration
    public var cooldown: Duration
    public var shortBackgroundThreshold: Duration

    public private(set) var lastBackgroundAt: ContinuousClock.Instant?
    public private(set) var lastRunAt: ContinuousClock.Instant?

    public init(
        initialDelay: Duration = .milliseconds(800),
        cooldown: Duration = .seconds(45),
        shortBackgroundThreshold: Duration = .seconds(20)
    ) {
        self.initialDelay = initialDelay
        self.cooldown = cooldown
        self.shortBackgroundThreshold = shortBackgroundThreshold
    }

    public mutating func enteredBackground(at now: ContinuousClock.Instant) {
        lastBackgroundAt = now
    }

    public mutating func markRan(at now: ContinuousClock.Instant) {
        lastRunAt = now
    }

    public mutating func reset() {
        lastBackgroundAt = nil
        lastRunAt = nil
    }

    public func evaluate(isInitial: Bool, at now: ContinuousClock.Instant) -> Action {
        if isInitial {
            return initialDelay > .zero ? .deferBy(initialDelay) : .runNow
        }
        if let lastRunAt,
           now >= lastRunAt,
           lastRunAt.duration(to: now) < cooldown,
           let lastBackgroundAt,
           now >= lastBackgroundAt,
           lastBackgroundAt.duration(to: now) < shortBackgroundThreshold {
            return .skip
        }
        return .runNow
    }
}
