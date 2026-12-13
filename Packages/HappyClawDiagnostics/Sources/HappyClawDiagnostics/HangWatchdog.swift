// Main-thread stack sampling adapted from nwverse/persona (apple/Persona/App/MainThreadWatchdog.swift), MIT License.
// See THIRD_PARTY_NOTICES.md.
import Foundation
import HappyClawKit

/// The watchdog's state machine, free of threads and clocks so every path is unit-testable.
///
/// Every `tick` either sends a new ping to the main queue, or — while one is outstanding — checks
/// whether it has been waiting longer than `threshold`; the first tick past the threshold takes a
/// snapshot of what the main thread had open (`HCPerfBreadcrumbs`). When the main queue finally
/// answers, a reply later than `threshold` is a hang.
///
/// A gap between ticks much longer than the tick interval means the whole process was suspended
/// (background, debugger): the outstanding ping is dropped instead of being reported as a hang.
public struct HCHangDetector: Sendable {
    public enum TickAction: Equatable, Sendable {
        case none
        /// Post a ping carrying this id to the main queue.
        case sendPing(id: UInt64)
        /// The outstanding ping crossed the threshold: snapshot the main thread now.
        case captureSnapshot
    }

    public struct Hang: Equatable, Sendable {
        public let durationNanos: UInt64
        public let snapshot: HCPerfMainThreadSnapshot?
        public var durationMs: Int { Int(durationNanos / 1_000_000) }
    }

    public let thresholdNanos: UInt64
    public let suspendGapNanos: UInt64
    private var lastTick: UInt64?
    private var outstandingID: UInt64?
    private var outstandingSince: UInt64 = 0
    private var nextID: UInt64 = 0
    private var snapshot: HCPerfMainThreadSnapshot?
    private var captured = false

    public init(thresholdMs: Double = 250, suspendGapMs: Double = 1_500) {
        thresholdNanos = UInt64(max(1, thresholdMs) * 1_000_000)
        suspendGapNanos = UInt64(max(thresholdMs * 2, suspendGapMs) * 1_000_000)
    }

    public var isAwaitingPong: Bool { outstandingID != nil }

    public mutating func tick(now: UInt64) -> TickAction {
        defer { lastTick = now }
        if let lastTick, now > lastTick, now - lastTick > suspendGapNanos {
            // The process did not run for a while; whatever is outstanding is not a hang.
            outstandingID = nil
            snapshot = nil
            captured = false
        }
        guard outstandingID != nil else {
            nextID &+= 1
            outstandingID = nextID
            outstandingSince = now
            captured = false
            snapshot = nil
            return .sendPing(id: nextID)
        }
        if !captured, now > outstandingSince, now - outstandingSince >= thresholdNanos {
            captured = true
            return .captureSnapshot
        }
        return .none
    }

    public mutating func record(snapshot: HCPerfMainThreadSnapshot) {
        guard outstandingID != nil else { return }
        self.snapshot = snapshot
    }

    /// The main queue ran the ping `id` at `answeredAt`.
    public mutating func pong(id: UInt64, answeredAt: UInt64) -> Hang? {
        guard id == outstandingID else { return nil }
        outstandingID = nil
        let waited = answeredAt > outstandingSince ? answeredAt - outstandingSince : 0
        let taken = snapshot
        snapshot = nil
        captured = false
        guard waited >= thresholdNanos else { return nil }
        return Hang(durationNanos: waited, snapshot: taken)
    }
}

/// Detects main-thread hangs in the running app and records them in `HCPerformanceReportStore`
/// and `HCDiagnosticsLog`, naming the `HCPerf` intervals that were open (see `HCHangDetector`).
///
/// One timer on a utility queue every 100 ms (with leeway, so the system can coalesce wakeups) and,
/// at most once per tick, an empty block on the main
/// queue. Not started in unit tests or app extensions.
public final class HCHangWatchdog: @unchecked Sendable {
    public static let shared = HCHangWatchdog()

    /// Called on the watchdog queue for every hang (tests, live counters).
    public var onHang: (@Sendable (HCPerformanceReport) -> Void)?

    private let queue = DispatchQueue(label: "io.happyclaw.diagnostics.hang-watchdog", qos: .userInitiated)
    private let tickInterval: DispatchTimeInterval
    private let store: HCPerformanceReportStore
    private let log: HCDiagnosticsLog
    private let breadcrumbs: HCPerfBreadcrumbs
    private var detector: HCHangDetector
    private var timer: DispatchSourceTimer?
    /// The main thread's Mach port, sampled once a ping is past the threshold (Persona's
    /// `MainThreadWatchdog`): the stack says where the main thread was stuck, which the
    /// `HCPerf` intervals alone cannot when the work is unmarked.
    private var mainThread: thread_act_t?
    private let stackCapacity = 64
    private let stackBuffer: UnsafeMutablePointer<UInt64>
    /// Raw addresses of the current outstanding ping's sample (watchdog queue only).
    private var pendingStack: [UInt64] = []
    /// Sample the main thread's stack when a hang is detected (on by default; one suspend of a
    /// few microseconds per hang over the threshold).
    public var capturesMainThreadStack = true
    /// Stacks are sampled at most this many times per process run: each sample suspends the main
    /// thread for a few microseconds, and a run that hangs over and over needs no more evidence.
    static let maxStackSamplesPerRun = 20
    private var stackSamplesTaken = 0
    /// Hangs seen this process run (read on the watchdog queue).
    private var hangCount = 0
    private var totalHangNanos: UInt64 = 0

    public init(
        thresholdMs: Double = 250,
        tickIntervalMs: Int = 100,
        store: HCPerformanceReportStore = .shared,
        log: HCDiagnosticsLog = .shared,
        breadcrumbs: HCPerfBreadcrumbs = .shared
    ) {
        detector = HCHangDetector(thresholdMs: thresholdMs)
        tickInterval = .milliseconds(max(10, tickIntervalMs))
        self.store = store
        self.log = log
        self.breadcrumbs = breadcrumbs
        stackBuffer = UnsafeMutablePointer<UInt64>.allocate(capacity: stackCapacity)
    }

    deinit { stackBuffer.deallocate() }

    public func start() {
        // The main thread's port (no extra send right is taken). Read right away when started on
        // the main thread: a launch that blocks the main queue is the first hang worth a stack,
        // and a port read from a block queued behind it would arrive only after that hang.
        let queue = queue
        if pthread_main_np() != 0 {
            let port = pthread_mach_thread_np(pthread_self())
            queue.sync { mainThread = port }
        } else {
            DispatchQueue.main.async { [weak self] in
                let port = pthread_mach_thread_np(pthread_self())
                queue.async { self?.mainThread = port }
            }
        }
        queue.async { [self] in
            // Resolve the sampler's code path once, while no thread is suspended (see `warmUp`).
            HCMainThreadStack.warmUp(buffer: stackBuffer, capacity: stackCapacity)
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + tickInterval, repeating: tickInterval, leeway: .milliseconds(25))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
        }
    }

    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    /// The main thread's port once known (tests).
    var mainThreadPortForTesting: thread_act_t? { queue.sync { mainThread } }

    /// Hang count and summed duration since launch.
    public func sessionTotals() -> (count: Int, totalMs: Int) {
        queue.sync { (hangCount, Int(totalHangNanos / 1_000_000)) }
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        switch detector.tick(now: now) {
        case .none:
            break
        case let .sendPing(id):
            pendingStack = []
            let queue = queue
            DispatchQueue.main.async { [weak self] in
                let answeredAt = DispatchTime.now().uptimeNanoseconds
                queue.async { [weak self] in self?.pong(id: id, answeredAt: answeredAt) }
            }
        case .captureSnapshot:
            detector.record(snapshot: breadcrumbs.snapshot(now: now))
            if capturesMainThreadStack, let mainThread, stackSamplesTaken < Self.maxStackSamplesPerRun {
                stackSamplesTaken += 1
                pendingStack = HCMainThreadStack.sample(mainThread, buffer: stackBuffer, capacity: stackCapacity)
            }
        }
    }

    private func pong(id: UInt64, answeredAt: UInt64) {
        let stack = pendingStack
        pendingStack = []
        guard let hang = detector.pong(id: id, answeredAt: answeredAt) else { return }
        hangCount += 1
        totalHangNanos += hang.durationNanos
        // Symbols are looked up only now, with the main thread running again.
        let report = Self.report(for: hang, stack: HCMainThreadStack.locate(stack).map(\.line))
        store.append(report)
        log.record(category: .app, level: hang.durationMs >= 1_000 ? .error : .warning,
                   title: "主线程卡顿 \(hang.durationMs)ms", detail: report.summary, durationMs: hang.durationMs)
        breadcrumbs.note("hang \(hang.durationMs)ms")
        HCPerf.markFromAnyThread("hang", "\(hang.durationMs)ms \(report.summary)")
        HCPerf.logHang(durationMs: hang.durationMs, summary: report.summary + " | " + (hang.snapshot?.recentBreadcrumbs.suffix(8).joined(separator: " | ") ?? ""))
        onHang?(report)
    }

    static func report(for hang: HCHangDetector.Hang, stack: [String] = [], capturedAt: Date = Date()) -> HCPerformanceReport {
        let open = hang.snapshot?.openIntervals ?? []
        let location = open.isEmpty ? "无已标记区间" : open.map(\.lane).joined(separator: " > ")
        return HCPerformanceReport(
            capturedAt: capturedAt,
            source: .watchdog,
            durationMs: hang.durationMs,
            appVersion: HCPerformanceReport.currentAppVersion(),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            summary: "主线程无响应 \(hang.durationMs)ms · \(location)",
            openIntervals: open,
            breadcrumbs: hang.snapshot?.recentBreadcrumbs,
            mainThreadStack: stack.isEmpty ? nil : stack
        )
    }
}

extension HCPerformanceReport {
    /// "1.2 (229)" for this build, as the reports record it.
    public static var appVersionDescription: String { currentAppVersion() }

    static func currentAppVersion() -> String {
        let short = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        return "\(short) (\(build))"
    }
}
