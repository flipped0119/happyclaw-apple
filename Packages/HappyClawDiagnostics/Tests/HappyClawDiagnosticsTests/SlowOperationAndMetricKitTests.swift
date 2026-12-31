import Foundation
import HappyClawKit
import Testing
@testable import HappyClawDiagnostics

@Suite("MetricKit Empty Payload Filtering & Slow Operation Recorder")
struct SlowOperationAndMetricKitTests {
    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ start: Date) { self.current = start }

        func now() -> Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    @Test("Empty MetricKit daily payloads are filtered out while non-empty payloads are recorded")
    func metricKitEmptyDailyPayloadFiltering() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(86_400)

        // Zero-duration payload is empty
        let validMetrics = Data(#"{"timeStampBegin":"2026-01-01","cpuMetrics":{"cumulativeCPUTime":"10 sec"}}"#.utf8)
        #expect(HCCrashDiagnosticsCenter.isEmptyMetricPayloadJSON(validMetrics, timeStampBegin: start, timeStampEnd: start))

        // Metadata-only payload with empty/null metric blocks is empty
        let metadataOnly = Data(#"{"timeStampBegin":"2026-01-01","timeStampEnd":"2026-01-02","metaData":{"osVersion":"27"},"cpuMetrics":{},"signpostMetrics":[],"memoryMetrics":null}"#.utf8)
        #expect(HCCrashDiagnosticsCenter.isEmptyMetricPayloadJSON(metadataOnly, timeStampBegin: start, timeStampEnd: end))

        // Non-empty diagnostic payload check
        #expect(HCCrashDiagnosticsCenter.isEmptyDiagnosticPayload(hasCrashes: false, hasHangs: false, hasCPU: false, hasDiskWrites: false))
        #expect(!HCCrashDiagnosticsCenter.isEmptyDiagnosticPayload(hasCrashes: false, hasHangs: true, hasCPU: false, hasDiskWrites: false))

        // Ingestion drops empty payload without polluting log
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-mk-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = HCCrashDiagnosticsCenter(baseDirectory: dir, performanceStore: HCPerformanceReportStore(directory: dir))
        let log = HCDiagnosticsLog(logDirectory: dir)

        #expect(!center.ingestDailyMetricPayloadJSON(metadataOnly, timeStampBegin: start, timeStampEnd: end, log: log))
        #expect(log.snapshot().isEmpty)

        // Non-empty payload is recorded once
        #expect(!HCCrashDiagnosticsCenter.isEmptyMetricPayloadJSON(validMetrics, timeStampBegin: start, timeStampEnd: end))
        #expect(center.ingestDailyMetricPayloadJSON(validMetrics, timeStampBegin: start, timeStampEnd: end, log: log))
        #expect(log.snapshot().count == 1)
        #expect(log.snapshot().first?.title == "MetricKit 日报指标已接收")
    }

    @Test("HCSlowOperationRecorder filters <16ms, deduplicates within 60s window, and redacts secrets")
    func slowOperationRecorderThresholdWindowAndRedaction() {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let recorder = HCSlowOperationRecorder(
            thresholdMs: 16,
            windowSeconds: 60,
            maxSamples: 16,
            now: { clock.now() }
        )

        // Sub-16ms operations are ignored
        #expect(!recorder.record(operation: "markdown.parse", durationMs: 0))
        #expect(!recorder.record(operation: "markdown.parse", durationMs: 15))
        #expect(recorder.snapshot().isEmpty)

        // First >=16ms sample opens a window and returns true
        #expect(recorder.record(operation: "cache.message_read", durationMs: 22, detail: "Authorization: Bearer secret_token_123456789"))
        var samples = recorder.snapshot()
        #expect(samples.count == 1)
        #expect(samples[0].operation == "cache.message_read")
        #expect(samples[0].durationMs == 22)
        #expect(samples[0].maxDurationMs == 22)
        #expect(samples[0].count == 1)
        #expect(samples[0].detail?.contains("secret_token_123456789") == false)
        #expect(samples[0].detail?.contains("[REDACTED]") == true)

        // Repeated hits within 60s coalesce without opening a second window
        clock.advance(by: 15)
        #expect(!recorder.record(operation: "cache.message_read", durationMs: 48, detail: "Authorization: Bearer secret_token_123456789"))
        clock.advance(by: 15)
        #expect(!recorder.record(operation: "cache.message_read", durationMs: 19, detail: "Authorization: Bearer secret_token_123456789"))

        samples = recorder.snapshot()
        #expect(samples.count == 1)
        #expect(samples[0].count == 3)
        #expect(samples[0].maxDurationMs == 48)
        #expect(samples[0].durationMs == 19)

        // After the 60s window expires, a new window opens and archives the old bucket
        clock.advance(by: 35)
        #expect(recorder.record(operation: "cache.message_read", durationMs: 30, detail: "Authorization: Bearer secret_token_123456789"))
        samples = recorder.snapshot()
        #expect(samples.count == 2)
        #expect(samples[0].count == 1)
        #expect(samples[0].durationMs == 30)
        #expect(samples[1].count == 3)
        #expect(samples[1].maxDurationMs == 48)
    }

    @Test("HCSlowOperationSink scoped handler captures >=16ms operations cleanly")
    func slowOperationSinkScopedForwarding() {
        let recorder = HCSlowOperationRecorder(thresholdMs: 16, windowSeconds: 60)
        HCSlowOperationSink.withScopedHandler({ op, ms, detail in
            recorder.record(operation: op, durationMs: ms, detail: detail)
        }) {
            HCSlowOperationSink.emit(operation: HCPerf.Lane.markdownParse.rawValue, durationMs: 12, detail: nil)
            HCSlowOperationSink.emit(operation: HCPerf.Lane.markdownParse.rawValue, durationMs: 28, detail: "api_key=sk-1234567890abcdef")
        }

        let samples = recorder.snapshot()
        #expect(samples.count == 1)
        #expect(samples[0].operation == "markdown.parse")
        #expect(samples[0].durationMs == 28)
        #expect(samples[0].detail?.contains("sk-1234567890abcdef") == false)
    }
}
