import Foundation
import os

/// Main-thread performance instrumentation shared by every layer (Kit, Core, Session, Features).
///
/// - **Instruments.** Each `HCPerf.Lane` is an `os_signpost` interval under subsystem
///   `io.happyclaw.perf`, category `PointsOfInterest`, so the Points of Interest track shows which
///   hot path the main thread was in (snapshot apply, row configuration, Markdown parse, …).
/// - **Breadcrumbs.** Intervals that run on the main thread are also tracked in
///   `HCPerfBreadcrumbs`: the stack of intervals still open and a small ring of recently finished
///   ones. The hang watchdog (`HCHangWatchdog` in HappyClawDiagnostics) reads both from its own
///   thread when the main thread stops answering, so a hang report names what was in flight.
///
/// Cost when Instruments is not recording: one `OSSignposter.isEnabled` check, one
/// `pthread_main_np` check and, on the main thread, one unfair-lock round trip per interval.
/// Nothing leaves the device.
public enum HCPerf {
    /// The hot paths worth a lane of their own. Raw values appear in Instruments and hang reports.
    public enum Lane: String, Sendable, CaseIterable {
        case snapshotApply = "list.snapshot_apply"
        case listModel = "list.model"
        case rowConfigure = "list.row_configure"
        case rowMeasure = "list.row_measure"
        case markdownParse = "markdown.parse"
        case inlineMarkdownParse = "markdown.inline_parse"
        case codeHighlight = "markdown.code_highlight"
        case streamDelta = "stream.delta_apply"
        case streamReveal = "stream.reveal"
        case messageCacheRead = "cache.message_read"
        case messageCacheWrite = "cache.message_write"
        case localStoreWrite = "store.sqlite_write"
        case sessionOpen = "session.open"
        case wsFrame = "ws.frame"
        case jsonDecode = "json.decode"
        case timelineBuild = "timeline.build"
    }

    public static let subsystem = "io.happyclaw.perf"
    private static let signposter = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)

    /// An interval in flight. Pass it back to `end(_:)` exactly once.
    public struct Interval: Sendable {
        fileprivate let lane: Lane
        fileprivate let state: OSSignpostIntervalState?
        fileprivate let breadcrumb: UInt64?
        fileprivate let startNanos: UInt64
    }

    @inline(__always)
    public static func begin(_ lane: Lane) -> Interval {
        let state: OSSignpostIntervalState? = signposter.isEnabled
            ? signposter.beginInterval(lane.signpostName, id: signposter.makeSignpostID())
            : nil
        let now = DispatchTime.now().uptimeNanoseconds
        let crumb = pthread_main_np() != 0 ? HCPerfBreadcrumbs.shared.open(lane, at: now) : nil
        return Interval(lane: lane, state: state, breadcrumb: crumb, startNanos: now)
    }

    @inline(__always)
    public static func end(_ interval: Interval) {
        if let state = interval.state { signposter.endInterval(interval.lane.signpostName, state) }
        let endedAt = DispatchTime.now().uptimeNanoseconds
        if let crumb = interval.breadcrumb {
            HCPerfBreadcrumbs.shared.close(crumb, lane: interval.lane, startedAt: interval.startNanos, endedAt: endedAt)
        }
        let elapsedNanos = endedAt >= interval.startNanos ? endedAt - interval.startNanos : 0
        if elapsedNanos >= HCSlowOperationSink.thresholdNanos {
            HCSlowOperationSink.emit(
                operation: interval.lane.rawValue,
                durationMs: Int(elapsedNanos / 1_000_000),
                detail: nil
            )
        }
    }

    /// Runs `body` inside a `lane` interval.
    @inline(__always)
    public static func measure<T>(_ lane: Lane, _ body: () throws -> T) rethrows -> T {
        let interval = begin(lane)
        defer { end(interval) }
        return try body()
    }

    /// A point event in Instruments plus a main-thread breadcrumb ("opened session X", "hang").
    public static func mark(_ name: StaticString, _ detail: String = "") {
        if signposter.isEnabled {
            signposter.emitEvent(name, "\(detail, privacy: .public)")
        }
        if pthread_main_np() != 0 {
            HCPerfBreadcrumbs.shared.note(detail.isEmpty ? "\(name)" : "\(name) \(detail)")
        }
    }

    /// `mark` for a detail that identifies the user's data (a session id): Instruments shows it
    /// only where private data is enabled. The on-device breadcrumb keeps it, as hang reports stay
    /// local until the user exports them.
    public static func mark(_ name: StaticString, private detail: String) {
        if signposter.isEnabled {
            signposter.emitEvent(name, "\(detail, privacy: .private)")
        }
        if pthread_main_np() != 0 {
            HCPerfBreadcrumbs.shared.note("\(name) \(detail)")
        }
    }

    /// A point event from a background thread (the hang watchdog); adds no breadcrumb.
    public static func markFromAnyThread(_ name: StaticString, _ detail: String) {
        guard signposter.isEnabled else { return }
        signposter.emitEvent(name, "\(detail, privacy: .public)")
    }

    private static let hangLogger = Logger(subsystem: subsystem, category: "hang")

    /// One unified-log line per detected hang, so `log stream --predicate 'subsystem ==
    /// "io.happyclaw.perf"'` (device console, simulator) shows them without opening the app.
    public static func logHang(durationMs: Int, summary: String) {
        hangLogger.notice("hang ms=\(durationMs, privacy: .public) \(summary, privacy: .public)")
    }
}

extension HCPerf.Lane {
    /// `OSSignposter` wants a `StaticString`; one literal per lane keeps the names grep-able.
    var signpostName: StaticString {
        switch self {
        case .snapshotApply: "list.snapshot_apply"
        case .listModel: "list.model"
        case .rowConfigure: "list.row_configure"
        case .rowMeasure: "list.row_measure"
        case .markdownParse: "markdown.parse"
        case .inlineMarkdownParse: "markdown.inline_parse"
        case .codeHighlight: "markdown.code_highlight"
        case .streamDelta: "stream.delta_apply"
        case .streamReveal: "stream.reveal"
        case .messageCacheRead: "cache.message_read"
        case .messageCacheWrite: "cache.message_write"
        case .localStoreWrite: "store.sqlite_write"
        case .sessionOpen: "session.open"
        case .wsFrame: "ws.frame"
        case .jsonDecode: "json.decode"
        case .timelineBuild: "timeline.build"
        }
    }
}

/// What the main thread was doing: open intervals (outermost first) and recent breadcrumbs.
public struct HCPerfMainThreadSnapshot: Sendable, Equatable, Codable {
    public struct OpenInterval: Sendable, Equatable, Codable {
        public let lane: String
        /// How long the interval had been open when the snapshot was taken.
        public let openForMs: Int

        public init(lane: String, openForMs: Int) {
            self.lane = lane
            self.openForMs = openForMs
        }
    }

    public let openIntervals: [OpenInterval]
    /// Oldest first, e.g. `"list.snapshot_apply 38ms"` or `"session.open stress-0-1"`.
    public let recentBreadcrumbs: [String]

    public init(openIntervals: [OpenInterval], recentBreadcrumbs: [String]) {
        self.openIntervals = openIntervals
        self.recentBreadcrumbs = recentBreadcrumbs
    }

    public static let empty = HCPerfMainThreadSnapshot(openIntervals: [], recentBreadcrumbs: [])
}

/// Thread-safe record of main-thread intervals, readable from any thread.
public final class HCPerfBreadcrumbs: @unchecked Sendable {
    public static let shared = HCPerfBreadcrumbs()

    private struct Open {
        let token: UInt64
        let lane: HCPerf.Lane
        let startedAt: UInt64
    }

    private let lock = OSAllocatedUnfairLock()
    private let capacity: Int
    /// Finished intervals shorter than this are not kept as breadcrumbs (Instruments still has them).
    private let minimumBreadcrumbNanos: UInt64
    private var open: [Open] = []
    private var ring: [String] = []
    private var ringStart = 0
    private var nextToken: UInt64 = 0

    public init(capacity: Int = 32, minimumBreadcrumbMs: Double = 4) {
        self.capacity = max(4, capacity)
        self.minimumBreadcrumbNanos = UInt64(max(0, minimumBreadcrumbMs) * 1_000_000)
        ring.reserveCapacity(self.capacity)
    }

    func open(_ lane: HCPerf.Lane, at now: UInt64) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        nextToken &+= 1
        // A body that threw past `end` (or forgot it) must not grow the stack without bound.
        if open.count >= 64 { open.removeFirst(open.count - 63) }
        open.append(Open(token: nextToken, lane: lane, startedAt: now))
        return nextToken
    }

    func close(_ token: UInt64, lane: HCPerf.Lane, startedAt: UInt64, endedAt: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if let index = open.lastIndex(where: { $0.token == token }) {
            open.remove(at: index)
        }
        let elapsed = endedAt >= startedAt ? endedAt - startedAt : 0
        guard elapsed >= minimumBreadcrumbNanos else { return }
        appendLocked("\(lane.rawValue) \(elapsed / 1_000_000)ms")
    }

    /// Records a free-form breadcrumb (session switches, scene phase changes, hangs).
    public func note(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        appendLocked(String(text.prefix(160)))
    }

    public func snapshot(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> HCPerfMainThreadSnapshot {
        lock.lock(); defer { lock.unlock() }
        let intervals = open.map { item in
            HCPerfMainThreadSnapshot.OpenInterval(
                lane: item.lane.rawValue,
                openForMs: Int((now >= item.startedAt ? now - item.startedAt : 0) / 1_000_000)
            )
        }
        let crumbs = ring.count < capacity ? ring : Array(ring[ringStart...] + ring[..<ringStart])
        return HCPerfMainThreadSnapshot(openIntervals: intervals, recentBreadcrumbs: crumbs)
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        open.removeAll()
        ring.removeAll(keepingCapacity: true)
        ringStart = 0
    }

    private func appendLocked(_ text: String) {
        if ring.count < capacity {
            ring.append(text)
        } else {
            ring[ringStart] = text
            ringStart = (ringStart + 1) % capacity
        }
    }

    // MARK: Testing

    /// Opens an interval on the calling thread as if it were the main thread (tests run off-main).
    @_spi(Testing) public func openForTesting(_ lane: HCPerf.Lane, at now: UInt64) -> UInt64 { open(lane, at: now) }

    @_spi(Testing) public func closeForTesting(_ token: UInt64, lane: HCPerf.Lane, startedAt: UInt64, endedAt: UInt64) {
        close(token, lane: lane, startedAt: startedAt, endedAt: endedAt)
    }
}

/// Zero-overhead slow-operation forwarding hook (`>= 16ms`) from `HappyClawKit`/`HappyClawCore`
/// to `HappyClawDiagnostics.HCSlowOperationRecorder`. When no handler is installed (Widgets,
/// ShareExtension), recording is a fast no-op.
public enum HCSlowOperationSink {
    public static let thresholdMs = 16
    static let thresholdNanos: UInt64 = UInt64(thresholdMs) * 1_000_000

    public typealias Handler = @Sendable (_ operation: String, _ durationMs: Int, _ detail: String?) -> Void

    private enum ScopedOverride: Sendable {
        case disabled
        case handler(Handler)
    }

    private final class Box: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock()
        private var handler: Handler?

        func get() -> Handler? { lock.withLock { handler } }
        func set(_ next: Handler?) { lock.withLock { handler = next } }
    }

    private static let box = Box()
    @TaskLocal private static var scopedOverride: ScopedOverride?

    public static func setHandler(_ handler: Handler?) {
        box.set(handler)
    }

    public static func withScopedHandler<T>(_ handler: @escaping Handler, operation: () throws -> T) rethrows -> T {
        try $scopedOverride.withValue(.handler(handler), operation: operation)
    }

    public static func withScopedHandler<T>(_ handler: @escaping Handler, operation: () async throws -> T) async rethrows -> T {
        try await $scopedOverride.withValue(.handler(handler), operation: operation)
    }

    public static func emit(operation: String, durationMs: Int, detail: String? = nil) {
        guard durationMs >= thresholdMs else { return }
        let active: Handler?
        switch scopedOverride {
        case .disabled:
            return
        case let .handler(override):
            active = override
        case nil:
            active = box.get()
        }
        active?(operation, durationMs, detail)
    }
}
