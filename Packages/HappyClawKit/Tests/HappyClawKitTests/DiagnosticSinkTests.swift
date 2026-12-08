import Foundation
import Testing
@testable import HappyClawKit

@Suite("HCDiagnosticSink", .serialized)
struct DiagnosticSinkTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [HCDiagnosticEvent] = []

        func append(_ event: HCDiagnosticEvent) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> [HCDiagnosticEvent] {
            lock.withLock { events }
        }
    }

    @Test("HCDiagnosticSink is a safe no-op when unset and forwards structured events when installed")
    func sinkNoOpAndForwarding() throws {
        HCDiagnosticSink.setHandler(nil)
        defer { HCDiagnosticSink.setHandler(nil) }

        // No handler installed -> must stay a safe no-op.
        HCDiagnosticSink.record(category: .http, level: .info, title: "GET /ignored")

        let recorder = Recorder()
        HCDiagnosticSink.setHandler { event in
            recorder.append(event)
        }

        HCDiagnosticSink.record(
            category: .network,
            level: .warning,
            title: "网络连接中断",
            detail: "切换自 Wi-Fi",
            durationMs: 120,
            statusCode: 503
        )

        let events = recorder.snapshot()
        #expect(events.count == 1)
        let first = try #require(events.first)
        #expect(first.category == .network)
        #expect(first.level == .warning)
        #expect(first.title == "网络连接中断")
        #expect(first.detail == "切换自 Wi-Fi")
        #expect(first.durationMs == 120)
        #expect(first.statusCode == 503)

        // Clearing handler stops further deliveries.
        HCDiagnosticSink.setHandler(nil)
        HCDiagnosticSink.record(category: .app, level: .error, title: "after clear")
        #expect(recorder.snapshot().count == 1)
    }

    @Test("HappyClawAPIError.recordAndMapTransportError emits error event through HCDiagnosticSink")
    func transportErrorEmitsThroughSink() throws {
        let recorder = Recorder()
        HCDiagnosticSink.setHandler { recorder.append($0) }
        defer { HCDiagnosticSink.setHandler(nil) }

        let mapped = HappyClawAPIError.recordAndMapTransportError(
            URLError(.appTransportSecurityRequiresSecureConnection),
            title: "GET /api/groups",
            startedAt: Date().addingTimeInterval(-0.05),
            retried: true
        )

        if case HappyClawAPIError.insecureTransportBlocked = mapped {
            // Expected
        } else {
            Issue.record("Expected .insecureTransportBlocked, got \(mapped)")
        }

        let captured = try #require(recorder.snapshot().first)
        #expect(captured.category == .http)
        #expect(captured.level == .error)
        #expect(captured.title == "GET /api/groups")
        #expect((captured.detail ?? "").contains("重试后仍失败"))
        #expect((captured.durationMs ?? -1) >= 0)
    }
}
