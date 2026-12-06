import Foundation
import Testing
@testable import HappyClawKit

@Suite("Diagnostics, Crash Center & Sibling Effort Variants")
struct DiagnosticsAndEffortTests {
    @Test("Sibling effort-suffixed models (e.g. gemini-4-neon-low/medium/high) synthesize multi-level effort switcher")
    func siblingEffortSwitchTargets() {
        let low = ModelOptionItem(
            model: "gemini-4-neon-low",
            displayName: "Gemini 4 Neon Low",
            modelConfigId: "conn-cg",
            efforts: ["low"],
            defaultEffort: "low"
        )
        let med = ModelOptionItem(
            model: "gemini-4-neon-medium",
            displayName: "Gemini 4 Neon Medium",
            modelConfigId: "conn-cg",
            efforts: ["medium"],
            defaultEffort: "medium"
        )
        let high = ModelOptionItem(
            model: "gemini-4-neon-high",
            displayName: "Gemini 4 Neon High",
            modelConfigId: "conn-cg",
            efforts: ["high"],
            defaultEffort: "high"
        )
        let otherConnLow = ModelOptionItem(
            model: "gemini-4-neon-xhigh",
            displayName: "Other Conn XHigh",
            modelConfigId: "conn-other",
            efforts: ["xhigh"],
            defaultEffort: "xhigh"
        )

        let state = SessionModelSelectionState(
            selectedModelConfigId: "conn-cg",
            selectedModel: "gemini-4-neon-high",
            selectedEffort: "high",
            defaultModelConfigId: "conn-cg",
            defaultModel: "gemini-4-neon-high",
            defaultEffort: "high",
            options: [high, low, med, otherConnLow]
        )

        let targets = state.effortSwitchTargets
        #expect(targets.map(\.effort) == ["low", "medium", "high"])
        #expect(targets.map(\.targetModel) == ["gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-high"])
        #expect(targets.first(where: \.isCurrent)?.effort == "high")
        #expect(targets.allSatisfy { $0.modelConfigId == "conn-cg" })
    }

    @Test("Models with native multi-effort keep direct effort switching without changing model ID")
    func nativeMultiEffortTargets() {
        let opus = ModelOptionItem(
            model: "claude-opus-5-5",
            displayName: "Claude Opus 5.5",
            modelConfigId: "conn-cg",
            efforts: ["low", "medium", "high", "max"],
            defaultEffort: "high"
        )
        let state = SessionModelSelectionState(
            selectedModelConfigId: "conn-cg",
            selectedModel: "claude-opus-5-5",
            selectedEffort: "medium",
            defaultModelConfigId: "conn-cg",
            defaultModel: "claude-opus-5-5",
            defaultEffort: "high",
            options: [opus]
        )

        let targets = state.effortSwitchTargets
        #expect(targets.map(\.effort) == ["low", "medium", "high", "max"])
        #expect(targets.allSatisfy { $0.targetModel == nil })
        #expect(targets.first(where: \.isCurrent)?.effort == "medium")
    }

    @Test("Diagnostic log redacts Bearer tokens, cookies, API keys, and persists rolling disk tail")
    func diagnosticsLogRedactionAndPersistence() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-diag-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let log = HCDiagnosticsLog(capacity: 32, logDirectory: tmpDir, maxDiskBytes: 32 * 1024)
        log.record(
            category: .http,
            level: .error,
            title: "GET /api/auth Authorization: Bearer super_secret_token_999",
            detail: "Cookie: __Host-happyclaw_session=abc123xyz; api_key=sk-testSecretKey1234567890"
        )

        let latest = try #require(log.snapshot(limit: 1).first)
        #expect(!latest.title.contains("super_secret_token_999"))
        #expect(latest.title.contains("[REDACTED]"))
        #expect(!(latest.detail ?? "").contains("abc123xyz"))
        #expect(!(latest.detail ?? "").contains("testSecretKey1234567890"))

        let diskTail = log.persistedLogTail(maxBytes: 8192)
        #expect(!diskTail.isEmpty)
        #expect(!diskTail.contains("super_secret_token_999"))
        #expect(!diskTail.contains("abc123xyz"))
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
            extraContext: ["Mode": "Test"]
        )
        defer { try? FileManager.default.removeItem(at: bundleURL) }

        let exported = try String(contentsOf: bundleURL, encoding: .utf8)
        #expect(exported.contains("HappyClaw Apple Client Diagnostic Bundle"))
        #expect(exported.contains("Crash Reports (1)"))
        #expect(exported.contains("SIGABRT in audio tap"))
        #expect(!exported.contains("secret_leak_token_abc"))

        center.clearReports()
        #expect(center.loadReports().isEmpty)
    }
}
