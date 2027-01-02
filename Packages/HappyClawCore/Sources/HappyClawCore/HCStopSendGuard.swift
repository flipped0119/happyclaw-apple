import Foundation

/// Anti-mistap coyote-time guard and stopping-patience state machine for the morphing
/// Stop ↔ Send composer button (modeled after Alma `StopSendGuard`).
///
/// - Tapping Stop enters `stopping` immediately (zero-frame feedback, suppresses duplicate taps)
///   for up to `stopPatience` (10 s), after which Stop is offered again so a stuck stop request
///   never leaves the user unable to retry.
/// - When generation ends (either after Stop or naturally), touch/pointer taps on the Send button
///   are briefly ignored (`stopGuard` 450 ms / `naturalEndGuard` 350 ms) so a finger already in
///   flight toward Stop cannot accidentally send a draft. Hardware keyboard Return is never gated.
public struct HCStopSendGuard: Sendable, Equatable {
    public static let stopPatience: TimeInterval = 10.0
    public static let stopGuard: TimeInterval = 0.45
    public static let naturalEndGuard: TimeInterval = 0.35
    private static let deadlineEpsilon: TimeInterval = 1e-9

    public private(set) var stoppedAt: TimeInterval?
    public private(set) var endedAt: TimeInterval?
    public private(set) var endedByStop = false

    public init() {}

    /// Whether a Stop request is currently in flight within `stopPatience` (10 s).
    public func isStopping(isGenerating: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        remainingStopPatience(isGenerating: isGenerating, now: now) != nil
    }

    /// Remaining seconds until `stopPatience` expires (`nil` when not stopping or expired).
    public func remainingStopPatience(isGenerating: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        guard isGenerating, let at = stoppedAt, now.isFinite, at.isFinite else { return nil }
        let elapsed = now - at
        guard elapsed >= 0 else { return nil }
        let rem = Self.stopPatience - elapsed
        return rem > Self.deadlineEpsilon ? rem : nil
    }

    /// Records a Stop tap. Returns `false` if not generating or already within `stopPatience`.
    @discardableResult
    public mutating func beginStop(isGenerating: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard isGenerating, now.isFinite, !isStopping(isGenerating: true, now: now) else { return false }
        stoppedAt = now
        endedAt = nil
        endedByStop = false
        return true
    }

    /// Reverts the local stopping state when a stop request explicitly fails while generation continues.
    public mutating func cancelStop() {
        stoppedAt = nil
    }

    /// Notifies the guard of an `isGenerating` transition.
    public mutating func generationChanged(
        wasGenerating: Bool,
        isGenerating: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        if isGenerating {
            endedAt = nil
            endedByStop = false
            return
        }
        if wasGenerating {
            endedAt = now.isFinite ? now : nil
            endedByStop = stoppedAt != nil
            stoppedAt = nil
        }
    }

    /// Whether a touch/pointer tap on the Send button should be swallowed by the coyote-time window.
    /// Deliberate hardware Return / keyboard shortcuts should bypass this check.
    public func isTapGuarded(isGenerating: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        remainingGuard(isGenerating: isGenerating, now: now) != nil
    }

    /// Remaining seconds until the current coyote-time guard expires (`nil` if inactive).
    public func remainingGuard(isGenerating: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        guard !isGenerating, let ended = endedAt, now.isFinite, ended.isFinite else { return nil }
        let elapsed = now - ended
        guard elapsed >= 0 else { return nil }
        let window = endedByStop ? Self.stopGuard : Self.naturalEndGuard
        let rem = window - elapsed
        return rem > Self.deadlineEpsilon ? rem : nil
    }

    /// Clears all pending stop/coyote state (e.g. on session switch or account teardown).
    public mutating func reset() {
        stoppedAt = nil
        endedAt = nil
        endedByStop = false
    }
}
