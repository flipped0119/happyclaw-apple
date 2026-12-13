import Foundation
import Testing
import HappyClawKit
@testable import HappyClawDiagnostics

@Suite("Hang watchdog & performance reports")
struct HangWatchdogTests {
    private let ms: UInt64 = 1_000_000

    @Test("A ping answered later than the threshold is a hang carrying the snapshot taken when it crossed")
    func reportsHangWithSnapshot() {
        var detector = HCHangDetector(thresholdMs: 250, suspendGapMs: 1_500)
        #expect(detector.tick(now: 0) == .sendPing(id: 1))
        #expect(detector.tick(now: 50 * ms) == .none)
        #expect(detector.tick(now: 260 * ms) == .captureSnapshot)
        let snapshot = HCPerfMainThreadSnapshot(
            openIntervals: [.init(lane: HCPerf.Lane.snapshotApply.rawValue, openForMs: 240)],
            recentBreadcrumbs: ["session.select s1"]
        )
        detector.record(snapshot: snapshot)
        // Later ticks while still blocked neither re-ping nor re-snapshot.
        #expect(detector.tick(now: 310 * ms) == .none)
        let hang = detector.pong(id: 1, answeredAt: 700 * ms)
        #expect(hang?.durationMs == 700)
        #expect(hang?.snapshot == snapshot)
        #expect(!detector.isAwaitingPong)
        #expect(detector.tick(now: 720 * ms) == .sendPing(id: 2))
    }

    @Test("A prompt answer is not a hang, and a stale or unknown pong is ignored")
    func ignoresFastAndStalePongs() {
        var detector = HCHangDetector(thresholdMs: 250)
        _ = detector.tick(now: 0)
        #expect(detector.pong(id: 99, answeredAt: 400 * ms) == nil)
        #expect(detector.isAwaitingPong)
        #expect(detector.pong(id: 1, answeredAt: 30 * ms) == nil)
        #expect(!detector.isAwaitingPong)
        #expect(detector.pong(id: 1, answeredAt: 900 * ms) == nil)
    }

    @Test("A long gap between ticks (process suspended in background) drops the outstanding ping instead of reporting it")
    func suspendedProcessIsNotAHang() {
        var detector = HCHangDetector(thresholdMs: 250, suspendGapMs: 1_500)
        #expect(detector.tick(now: 0) == .sendPing(id: 1))
        // Next tick 30 s later: the app was suspended; a fresh ping replaces the old one.
        #expect(detector.tick(now: 30_000 * ms) == .sendPing(id: 2))
        #expect(detector.pong(id: 1, answeredAt: 30_010 * ms) == nil)
        #expect(detector.pong(id: 2, answeredAt: 30_020 * ms) == nil)
    }

    @Test("Breadcrumbs keep open main-thread intervals in order and a bounded ring of slow finished ones")
    func breadcrumbsRingAndOpenStack() {
        let crumbs = HCPerfBreadcrumbs(capacity: 4, minimumBreadcrumbMs: 4)
        let outer = crumbs.openForTesting(.sessionOpen, at: 0)
        let inner = crumbs.openForTesting(.markdownParse, at: 10 * ms)
        let open = crumbs.snapshot(now: 110 * ms)
        #expect(open.openIntervals.map(\.lane) == ["session.open", "markdown.parse"])
        #expect(open.openIntervals.map(\.openForMs) == [110, 100])

        crumbs.closeForTesting(inner, lane: .markdownParse, startedAt: 10 * ms, endedAt: 12 * ms) // 2 ms: not kept
        crumbs.closeForTesting(outer, lane: .sessionOpen, startedAt: 0, endedAt: 120 * ms)
        for index in 0..<5 { crumbs.note("n\(index)") }
        let done = crumbs.snapshot(now: 200 * ms)
        #expect(done.openIntervals.isEmpty)
        // Capacity 4: "session.open 120ms" and "n0" fell out, oldest first.
        #expect(done.recentBreadcrumbs == ["n1", "n2", "n3", "n4"])
    }

    @Test("Watchdog reports carry the open intervals and are stored newest first, bounded")
    func reportStoreRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HCPerformanceReportStore(directory: dir, capacity: 2)
        let hang = HCHangDetector.Hang(
            durationNanos: 640 * ms,
            snapshot: HCPerfMainThreadSnapshot(
                openIntervals: [.init(lane: "list.snapshot_apply", openForMs: 300), .init(lane: "list.row_measure", openForMs: 280)],
                recentBreadcrumbs: ["session.select abc", "cookie=happyclaw_session=secret-value"]
            )
        )
        let report = HCHangWatchdog.report(for: hang)
        #expect(report.summary.contains("640ms"))
        #expect(report.summary.contains("list.snapshot_apply > list.row_measure"))
        #expect(report.breadcrumbs?.last?.contains("secret-value") == false)
        store.append(report)
        store.append(HCPerformanceReport(source: .metricKitHang, durationMs: 1_200, appVersion: "1", osVersion: "27", summary: "b"))
        store.append(HCPerformanceReport(source: .metricKitCPU, durationMs: nil, appVersion: "1", osVersion: "27", summary: "c"))
        store.flush()

        let reloaded = HCPerformanceReportStore(directory: dir, capacity: 2).load()
        #expect(reloaded.map(\.summary) == ["c", "b"])
        #expect(reloaded.first?.source == .metricKitCPU)
    }

    @Test("Reports from a newer build with an unknown source or missing fields still decode")
    func decodesForwardCompatibleReports() throws {
        let json = #"[{"id":"x","source":"future.kind","summary":"s","capturedAt":"2026-12-13T00:00:00Z"}]"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([HCPerformanceReport].self, from: Data(json.utf8))
        #expect(decoded.first?.source == .unknown)
        #expect(decoded.first?.durationMs == nil)
        #expect(decoded.first?.detail == "")
    }

    @Test("The export bundle lists recorded hangs with what the main thread was doing")
    func bundleIncludesHangs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HCPerformanceReportStore(directory: dir)
        let center = HCCrashDiagnosticsCenter(baseDirectory: dir, performanceStore: store)
        store.append(HCHangWatchdog.report(for: .init(
            durationNanos: 910 * ms,
            snapshot: .init(openIntervals: [.init(lane: "markdown.parse", openForMs: 800)], recentBreadcrumbs: [])
        )))
        let text = center.buildDiagnosticBundleText()
        #expect(text.contains("Main-Thread Hangs & Performance Reports (1)"))
        #expect(text.contains("主线程进行中：markdown.parse(800ms)"))
    }
}
