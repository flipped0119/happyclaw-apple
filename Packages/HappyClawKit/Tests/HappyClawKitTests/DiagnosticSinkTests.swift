import Foundation
import Testing
@testable import HappyClawKit

@Suite("HCDiagnosticSink")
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

    @Test("HCDiagnosticSink is a safe no-op when disabled and forwards structured events in scoped handler")
    func sinkNoOpAndForwarding() throws {
        let recorder = Recorder()

        // Disabled scope must stay a safe no-op without touching process-wide state.
        HCDiagnosticSink.withDisabledSink {
            HCDiagnosticSink.record(category: .http, level: .info, title: "GET /ignored")
        }
        #expect(recorder.snapshot().isEmpty)

        HCDiagnosticSink.withScopedHandler({ event in
            recorder.append(event)
        }) {
            HCDiagnosticSink.record(
                category: .network,
                level: .warning,
                title: "网络连接中断",
                detail: "切换自 Wi-Fi",
                durationMs: 120,
                statusCode: 503
            )

            // Nested disabled scope silences events inside that block only.
            HCDiagnosticSink.withDisabledSink {
                HCDiagnosticSink.record(category: .app, level: .error, title: "silenced")
            }
        }

        let events = recorder.snapshot()
        #expect(events.count == 1)
        let first = try #require(events.first)
        #expect(first.category == .network)
        #expect(first.level == .warning)
        #expect(first.title == "网络连接中断")
        #expect(first.detail == "切换自 Wi-Fi")
        #expect(first.durationMs == 120)
        #expect(first.statusCode == 503)
    }

    @Test("HappyClawAPIError.recordAndMapTransportError emits error event through HCDiagnosticSink")
    func transportErrorEmitsThroughSink() throws {
        let recorder = Recorder()
        let mapped: Error = HCDiagnosticSink.withScopedHandler({ recorder.append($0) }) {
            HappyClawAPIError.recordAndMapTransportError(
                URLError(.appTransportSecurityRequiresSecureConnection),
                title: "GET /api/groups",
                startedAt: Date().addingTimeInterval(-0.05),
                retried: true
            )
        }

        if case HappyClawAPIError.insecureTransportBlocked = mapped {
            // Expected
        } else {
            Issue.record("Expected .insecureTransportBlocked, got \(mapped)")
        }

        let events = recorder.snapshot()
        #expect(events.count == 1)
        let captured = try #require(events.first)
        #expect(captured.category == .http)
        #expect(captured.level == .error)
        #expect(captured.title == "GET /api/groups")
        #expect((captured.detail ?? "").contains("重试后仍失败"))
        #expect((captured.durationMs ?? -1) >= 0)
    }

    @Test("HCDiagnosticSink async scoped handler propagates to child tasks without leaking to detached tasks")
    func asyncScopedHandlerIsolation() async {
        let recorder = Recorder()
        await HCDiagnosticSink.withScopedHandler({ recorder.append($0) }) {
            let child = Task {
                HCDiagnosticSink.record(category: .websocket, level: .info, title: "child-event")
            }
            await child.value

            let detached = Task.detached {
                HCDiagnosticSink.withDisabledSink {
                    HCDiagnosticSink.record(category: .websocket, level: .warning, title: "detached-event")
                }
            }
            await detached.value
        }

        let events = recorder.snapshot()
        #expect(events.count == 1)
        #expect(events.first?.title == "child-event")
    }
}
