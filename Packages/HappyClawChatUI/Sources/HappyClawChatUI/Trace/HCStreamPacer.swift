import Foundation
import QuartzCore

/// Pure value-type state machine for `HCStreamPacer` (Alma `StreamPacer` parity).
///
/// Downgrades streaming reveal cadence to `throttledInterval` (250 ms) whenever:
/// 1. The user typed in the composer within `typingHoldDuration` (1.2 s), OR
/// 2. The main run loop's busy ratio exceeds `enterBusyThreshold` (0.7), remaining
///    throttled with hysteresis until the busy ratio drops below `exitBusyThreshold` (0.4).
public struct HCStreamPacerState: Sendable, Equatable {
    public static let typingHoldDuration: TimeInterval = 1.2
    public static let throttledInterval: TimeInterval = 0.25
    /// Adaptive batching interval applied to oversized (`> StreamReveal.revealUpTo`) streaming
    /// replies even when the user is not typing and the main thread is not yet saturated.
    public static let longTextBatchInterval: TimeInterval = 0.12
    public static let enterBusyThreshold: Double = 0.7
    public static let exitBusyThreshold: Double = 0.4
    public static let sampleWindow: TimeInterval = 0.25

    public private(set) var lastTypingAt: TimeInterval?
    public private(set) var isMainThreadBusy: Bool = false
    public private(set) var lastBusyRatio: Double = 0
    private var awakeAt: TimeInterval?
    private var sleptAt: TimeInterval?
    private var windowBusy: TimeInterval = 0
    private var windowIdle: TimeInterval = 0

    public init() {}

    public mutating func noteTyping(at now: TimeInterval) {
        guard now.isFinite else { return }
        lastTypingAt = now
    }

    private static let boundaryEpsilon: TimeInterval = 1e-9

    public func isTypingActive(at now: TimeInterval) -> Bool {
        guard now.isFinite, let lastTypingAt else { return false }
        let elapsed = now - lastTypingAt
        return elapsed >= -Self.boundaryEpsilon && (elapsed + Self.boundaryEpsilon) < Self.typingHoldDuration
    }

    /// Updates main-thread busy state using hysteresis (`> 0.7` to enter, `< 0.4` to exit).
    public mutating func recordBusyRatio(_ ratio: Double) {
        guard ratio.isFinite else { return }
        let clamped = min(1.0, max(0.0, ratio))
        lastBusyRatio = clamped
        if isMainThreadBusy {
            if clamped < Self.exitBusyThreshold {
                isMainThreadBusy = false
            }
        } else if clamped > Self.enterBusyThreshold {
            isMainThreadBusy = true
        }
    }

    /// Feeds main `CFRunLoop` wait transitions (`enteringSleep == true` on `.beforeWaiting`,
    /// `false` on `.afterWaiting`). Computes busy ratio over each `sampleWindow`.
    public mutating func recordRunLoopTransition(enteringSleep: Bool, at now: TimeInterval) {
        guard now.isFinite else { return }
        if enteringSleep {
            if let awakeAt {
                windowBusy += max(0, now - awakeAt)
            }
            awakeAt = nil
            sleptAt = now
        } else {
            if let sleptAt {
                windowIdle += max(0, now - sleptAt)
            }
            sleptAt = nil
            awakeAt = now
        }
        let total = windowBusy + windowIdle
        if total >= Self.sampleWindow {
            recordBusyRatio(windowBusy / total)
            windowBusy = 0
            windowIdle = 0
        }
    }

    /// Clears transient wake/sleep timestamps when monitoring pauses so an idle gap between
    /// streams does not skew the next sample window, while preserving `isMainThreadBusy` /
    /// `lastBusyRatio` history so oversized (`>32KB`) turns never lose busy-state protection.
    public mutating func pauseRunLoopSamples() {
        awakeAt = nil
        sleptAt = nil
        windowBusy = 0
        windowIdle = 0
    }

    /// Full reset of run-loop counters and busy history (used by tests or explicit reset).
    public mutating func resetRunLoopSamples() {
        pauseRunLoopSamples()
        isMainThreadBusy = false
        lastBusyRatio = 0
    }

    public func isThrottled(at now: TimeInterval) -> Bool {
        isTypingActive(at: now) || isMainThreadBusy
    }

    public func minimumRevealInterval(at now: TimeInterval, isLongText: Bool = false) -> TimeInterval {
        if isThrottled(at: now) { return Self.throttledInterval }
        if isLongText { return Self.longTextBatchInterval }
        return 0
    }

    public func shouldPublish(at now: TimeInterval, lastPublishAt: TimeInterval?, isLongText: Bool = false) -> Bool {
        let minInterval = minimumRevealInterval(at: now, isLongText: isLongText)
        guard minInterval > 0, let lastPublishAt else { return true }
        return (now - lastPublishAt) + Self.boundaryEpsilon >= minInterval
    }
}

/// Process-wide streaming cadence pacer shared by `StreamRevealDriver` and `GlassChatComposer`.
///
/// Installs a single main-thread `CFRunLoopObserver` only while at least one streaming reveal
/// driver is actively ticking (reference-counted), guaranteeing zero idle CPU overhead.
@MainActor
public final class HCStreamPacer {
    public static let shared = HCStreamPacer()

    public private(set) var state = HCStreamPacerState()
    private var monitorRefCount = 0
    private var runLoopObserver: CFRunLoopObserver?

    public init() {}

    /// Notifies the shared pacer that the user just typed in the chat composer.
    public static func noteTyping() {
        shared.noteTyping(at: CACurrentMediaTime())
    }

    public func noteTyping(at now: TimeInterval = CACurrentMediaTime()) {
        state.noteTyping(at: now)
    }

    public func recordBusyRatio(_ ratio: Double) {
        state.recordBusyRatio(ratio)
    }

    public func isThrottled(at now: TimeInterval = CACurrentMediaTime()) -> Bool {
        state.isThrottled(at: now)
    }

    public func minimumRevealInterval(at now: TimeInterval = CACurrentMediaTime(), isLongText: Bool = false) -> TimeInterval {
        state.minimumRevealInterval(at: now, isLongText: isLongText)
    }

    public func shouldPublish(at now: TimeInterval, lastPublishAt: TimeInterval?, isLongText: Bool = false) -> Bool {
        state.shouldPublish(at: now, lastPublishAt: lastPublishAt, isLongText: isLongText)
    }

    public var isMonitoringRunLoop: Bool {
        runLoopObserver != nil
    }

    public func acquireRunLoopMonitor() {
        monitorRefCount += 1
        guard runLoopObserver == nil else { return }
        let activities: CFOptionFlags = CFRunLoopActivity.beforeWaiting.rawValue
            | CFRunLoopActivity.afterWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            activities,
            true,
            0
        ) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let enteringSleep = activity == .beforeWaiting
                self.state.recordRunLoopTransition(enteringSleep: enteringSleep, at: CACurrentMediaTime())
            }
        }
        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        runLoopObserver = observer
    }

    public func releaseRunLoopMonitor() {
        guard monitorRefCount > 0 else { return }
        monitorRefCount -= 1
        guard monitorRefCount == 0 else { return }
        teardownRunLoopObserver()
    }

    private func teardownRunLoopObserver() {
        if let observer = runLoopObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopObserverInvalidate(observer)
            runLoopObserver = nil
        }
        state.pauseRunLoopSamples()
    }
}

// MARK: - Live Thinking Disclosure & Tail Preview Policy

public enum HCThinkingDisplayMode: Sendable, Equatable {
    /// Single-line frameless header (`思考中 · Ns ⌄` or `思考了 Ns ⌄`).
    case collapsed
    /// Frameless header + faint 2–3 line top-faded live tail preview while actively thinking.
    case tailPreview
    /// Frameless header + full thinking body with leading vertical quote bar.
    case expanded
}

public enum HCThinkingManualOverride: Sendable, Equatable {
    case expanded
    case collapsed
}

/// Pure state machine and tail-line slicer for `StreamingThinkingCard` (Alma live thinking parity).
public enum HCThinkingDisclosurePolicy {
    public static let tailPreviewMaxLines = 3
    public static let tailPreviewMaxCharacters = 360

    public static func resolveMode(
        isThinkingActive: Bool,
        hasThinkingText: Bool,
        hasAnswerText: Bool,
        manualOverride: HCThinkingManualOverride?
    ) -> HCThinkingDisplayMode {
        guard hasThinkingText else { return .collapsed }
        if let manualOverride {
            return manualOverride == .expanded ? .expanded : .collapsed
        }
        if isThinkingActive && !hasAnswerText {
            return .tailPreview
        }
        return .collapsed
    }

    public static func nextOverride(afterTapping currentMode: HCThinkingDisplayMode) -> HCThinkingManualOverride {
        switch currentMode {
        case .expanded:
            return .collapsed
        case .collapsed, .tailPreview:
            return .expanded
        }
    }

    /// Extracts the trailing `maxLines` non-empty lines (bounded to `maxCharacters`) by scanning
    /// backwards from the end of `fullText` in O(tail) time so long reasoning histories never
    /// allocate or split the entire string on every reveal frame.
    public static func tailPreviewText(
        from fullText: String,
        maxLines: Int = tailPreviewMaxLines,
        maxCharacters: Int = tailPreviewMaxCharacters
    ) -> String {
        guard maxLines > 0, maxCharacters > 0, !fullText.isEmpty else { return "" }

        var collected: [String] = []
        collected.reserveCapacity(maxLines)
        var collectedChars = 0
        var lineEnd = fullText.endIndex

        while lineEnd > fullText.startIndex, collected.count < maxLines, collectedChars < maxCharacters {
            // Skip trailing newlines
            while lineEnd > fullText.startIndex {
                let prev = fullText.index(before: lineEnd)
                if fullText[prev].isNewline {
                    lineEnd = prev
                } else {
                    break
                }
            }
            guard lineEnd > fullText.startIndex else { break }

            // Walk backward to the start of this line (bounded to avoid scanning huge single lines past budget)
            var lineStart = lineEnd
            var scanned = 0
            let maxLineScan = maxCharacters + 64
            while lineStart > fullText.startIndex, scanned < maxLineScan {
                let prev = fullText.index(before: lineStart)
                if fullText[prev].isNewline { break }
                lineStart = prev
                scanned += 1
            }

            let trimmed = fullText[lineStart ..< lineEnd].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                let remainingBudget = maxCharacters - collectedChars - (collected.isEmpty ? 0 : 1)
                if remainingBudget <= 0 { break }
                let piece = trimmed.count <= remainingBudget ? trimmed : String(trimmed.suffix(remainingBudget))
                collected.append(piece)
                collectedChars += piece.count + (collected.count > 1 ? 1 : 0)
            }
            lineEnd = lineStart
            if scanned >= maxLineScan {
                break
            }
        }

        guard !collected.isEmpty else { return "" }
        return collected.reversed().joined(separator: "\n")
    }
}
