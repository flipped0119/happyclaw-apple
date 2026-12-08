import Foundation
import Testing
import HappyClawKit
@testable import HappyClawDiagnostics

@Suite("HappyClawDiagnostics Log & Crash Center", .serialized)
struct DiagnosticsCenterTests {
    @Test("HCDiagnosticsLog enforces bounded ring capacity and formats sanitized report")
    func diagnosticsLogRingBuffer() {
        let log = HCDiagnosticsLog(capacity: 16)
        for i in 1 ... 20 {
            log.record(category: .http, level: .info, title: "GET /api/item/\(i)", durationMs: i * 10, statusCode: 200)
        }
        let items = log.snapshot()
        #expect(items.count == 16)
        #expect(items.first?.title == "GET /api/item/20")
        let report = log.formattedReport(limit: 2)
        #expect(report.contains("GET /api/item/20"))
        #expect(report.contains("HTTP 200"))
        log.clear()
        #expect(log.snapshot().isEmpty)
    }

    @Test("Diagnostic log redacts Bearer tokens, JWTs, cookies, API keys, query tokens, and persists rolling disk tail")
    func diagnosticsLogRedactionAndPersistence() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-diag-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fakeJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdef123456"
        let log = HCDiagnosticsLog(capacity: 32, logDirectory: tmpDir, maxDiskBytes: 32 * 1024)
        log.record(
            category: .http,
            level: .error,
            title: "GET /api/auth?token=querySecret99&refresh_token=refTok88 Authorization: Bearer super_secret_token_999",
            detail: "Cookie: __Host-happyclaw_session=abc123xyz; api_key=sk-testSecretKey1234567890; jwt=\(fakeJWT); secret=myTopSecret"
        )

        let latest = try #require(log.snapshot(limit: 1).first)
        #expect(!latest.title.contains("super_secret_token_999"))
        #expect(!latest.title.contains("querySecret99"))
        #expect(!latest.title.contains("refTok88"))
        #expect(latest.title.contains("[REDACTED]"))
        #expect(!(latest.detail ?? "").contains("abc123xyz"))
        #expect(!(latest.detail ?? "").contains("testSecretKey1234567890"))
        #expect(!(latest.detail ?? "").contains("eyJhbGciOiJIUzI1NiIs"))
        #expect(!(latest.detail ?? "").contains("myTopSecret"))

        log.flushPendingDiskWrites()
        let diskTail = log.persistedLogTail(maxBytes: 8192)
        #expect(!diskTail.isEmpty)
        #expect(!diskTail.contains("super_secret_token_999"))
        #expect(!diskTail.contains("abc123xyz"))
        #expect(!diskTail.contains("eyJhbGciOiJIUzI1NiIs"))
    }

    @Test("HCDiagnosticsLog.withKitSink forwards HappyClawKit events and still redacts secrets")
    func kitSinkForwardsAndRedactsEvents() throws {
        let log = HCDiagnosticsLog(capacity: 16)
        log.withKitSink {
            HCDiagnosticSink.record(
                category: .http,
                level: .error,
                title: "POST /api/login Authorization: Bearer super_secret_token_999",
                detail: "Cookie: happyclaw_session=abc123xyz",
                durationMs: 42,
                statusCode: 401
            )
        }

        let captured = try #require(log.snapshot(limit: 1).first)
        #expect(captured.category == .http)
        #expect(captured.level == .error)
        #expect(captured.durationMs == 42)
        #expect(captured.statusCode == 401)
        #expect(!captured.title.contains("super_secret_token_999"))
        #expect(captured.title.contains("[REDACTED]"))
        #expect(!(captured.detail ?? "").contains("abc123xyz"))
        #expect((captured.detail ?? "").contains("[REDACTED]"))
    }

    @Test("HCDiagnosticsLog.installSharedKitSink routes unscoped HappyClawKit events into shared log")
    func sharedKitSinkRoutesUnscopedEvents() throws {
        HCDiagnosticsLog.installSharedKitSink()
        let marker = "shared-sink-\(UUID().uuidString)"
        HCDiagnosticSink.record(
            category: .network,
            level: .info,
            title: "GET /health/\(marker) Authorization: Bearer super_secret_token_999"
        )

        let matched = HCDiagnosticsLog.shared.snapshot(limit: 120).first { $0.title.contains(marker) }
        let event = try #require(matched)
        #expect(event.category == .network)
        #expect(!event.title.contains("super_secret_token_999"))
        #expect(event.title.contains("[REDACTED]"))
    }

    @Test("utf8Prefix enforces strict UTF-8 byte ceiling on multi-byte Chinese text and boundary inputs")
    func utf8PrefixRespectsByteCeiling() {
        #expect(HCCrashDiagnosticsCenter.utf8Prefix("abc", maxBytes: 0) == "")
        #expect(HCCrashDiagnosticsCenter.utf8Prefix("abc", maxBytes: -5) == "")
        #expect(HCCrashDiagnosticsCenter.utf8Prefix("short", maxBytes: 100) == "short")

        let chinese = String(repeating: "崩溃诊断日志内容", count: 1000)
        #expect(chinese.utf8.count > 16_000)
        let bounded = HCCrashDiagnosticsCenter.utf8Prefix(chinese, maxBytes: 16_000)
        #expect(bounded.utf8.count <= 16_000)
        #expect(bounded.utf8.count > 15_900)
    }

    @Test("Crash diagnostics center persists redacted reports, prunes old entries, and writes export bundle")
    func crashDiagnosticsPersistenceAndExport() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-crash-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let center = HCCrashDiagnosticsCenter(baseDirectory: tmpDir)
        let record = HCCrashReportRecord(
            source: "MetricKit",
            appVersion: "0.4.0 (56)",
            osVersion: "iOS 27.0",
            summary: "SIGABRT in audio tap Bearer secret_leak_token_abc",
            detail: "0 libdispatch.dylib Cookie: __Host-happyclaw_session=secret_cookie_value"
        )
        center.saveRecord(record)

        let loaded = center.loadReports()
        #expect(loaded.count == 1)
        #expect(!loaded[0].summary.contains("secret_leak_token_abc"))
        #expect(!loaded[0].detail.contains("secret_cookie_value"))

        let bundleURL = try center.writeExportBundleFile(
            serverHost: "demo.example.com",
            extraContext: ["Mode": "Test", "Note": "Bearer super_secret_token_999"]
        )
        defer { try? FileManager.default.removeItem(at: bundleURL) }

        let exported = try String(contentsOf: bundleURL, encoding: .utf8)
        #expect(exported.contains("HappyClaw Apple Client Diagnostic Bundle"))
        #expect(exported.contains("Server Host: demo.example.com"))
        #expect(exported.contains("Crash Reports (1)"))
        #expect(exported.contains("SIGABRT in audio tap"))
        #expect(!exported.contains("secret_leak_token_abc"))
        #expect(!exported.contains("super_secret_token_999"))

        center.clearReports()
        #expect(center.loadReports().isEmpty)
    }
}
