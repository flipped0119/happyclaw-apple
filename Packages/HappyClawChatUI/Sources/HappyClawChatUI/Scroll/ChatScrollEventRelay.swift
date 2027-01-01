import Foundation
import HappyClawCore

/// Hands a native list's scroll phases and geometry samples to the chat page on the next
/// run-loop turn.
///
/// The Mac table measures, restores its anchor and scrolls from inside `updateNSView`; reporting
/// the resulting geometry synchronously wrote the page's SwiftUI state (`isContentUnderTopBar`,
/// the controller's bucket, the render window) during a view update. Events wait for the next
/// turn instead, the way the collection view's geometry reports do, and keep their order: a
/// phase change is delivered before the samples that followed it. Consecutive samples coalesce
/// into one, delivered against the last sample the page heard.
@MainActor
public final class ChatScrollEventRelay {
    public typealias PhaseKind = HCChatScrollPolicy.ScrollPhaseKind
    public typealias Scheduler = (@escaping @MainActor () -> Void) -> Void

    public enum Event: Equatable {
        case phase(old: PhaseKind, new: PhaseKind)
        case sample(ScrollSample)
        case streamingGlanceThresholdCrossed
    }

    public var onScrollPhase: (PhaseKind, PhaseKind) -> Void = { _, _ in }
    public var onScrollSample: (ScrollSample, ScrollSample) -> Void = { _, _ in }
    public var onStreamingGlanceThresholdCrossed: (() -> Void)? = nil

    /// Waiting for the next turn, in order.
    public private(set) var pending: [Event] = []
    /// The last sample the page heard; the first one is compared with an empty viewport.
    public private(set) var delivered = ScrollSample(
        isContentUnderTopBar: false,
        band: ChatVisibleBand(top: 0, bottom: 0, contentHeight: 0),
        bucket: nil
    )
    private var flushScheduled = false
    private var isCancelled = false
    private let schedule: Scheduler

    public init(schedule: @escaping Scheduler = ChatScrollEventRelay.nextRunLoopTurn) {
        self.schedule = schedule
    }

    public nonisolated static func nextRunLoopTurn(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { work() }
        }
    }

    public func phaseChanged(old: PhaseKind, new: PhaseKind) {
        enqueue(.phase(old: old, new: new))
    }

    public func sampleChanged(_ sample: ScrollSample) {
        if case .sample = pending.last {
            pending[pending.count - 1] = .sample(sample)
            return
        }
        enqueue(.sample(sample))
    }

    public func streamingGlanceThresholdCrossed() {
        if pending.last == .streamingGlanceThresholdCrossed { return }
        enqueue(.streamingGlanceThresholdCrossed)
    }

    /// The list was dismantled: drop what is waiting and deliver nothing more.
    public func cancel() {
        isCancelled = true
        pending.removeAll()
    }

    public func flush() {
        flushScheduled = false
        guard !isCancelled else { return }
        let events = pending
        pending.removeAll()
        for event in events {
            switch event {
            case let .phase(old, new):
                onScrollPhase(old, new)
            case let .sample(sample):
                guard sample != delivered else { continue }
                let old = delivered
                delivered = sample
                onScrollSample(old, sample)
            case .streamingGlanceThresholdCrossed:
                onStreamingGlanceThresholdCrossed?()
            }
        }
    }

    private func enqueue(_ event: Event) {
        guard !isCancelled else { return }
        pending.append(event)
        guard !flushScheduled else { return }
        flushScheduled = true
        schedule { [weak self] in self?.flush() }
    }
}
