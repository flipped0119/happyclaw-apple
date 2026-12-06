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

    @Test("utf8Prefix enforces strict UTF-8 byte ceiling on multi-byte Chinese text")
    func utf8PrefixRespectsByteCeiling() {
        let chinese = String(repeating: "崩溃诊断日志内容", count: 1000)
        #expect(chinese.utf8.count > 16_000)
        let bounded = HCCrashDiagnosticsCenter.utf8Prefix(chinese, maxBytes: 16_000)
        #expect(bounded.utf8.count <= 16_000)
        #expect(bounded.utf8.count > 15_900)
    }

    @Test("WebSocket PongCompletion handles pre-cancelled task, timeout, and normal pong without leaking continuation")
    func pongCompletionRacesAndTimeouts() async throws {
        // 1. Pre-cancelled task: onCancel runs before setContinuation -> must immediately throw CancellationError without hanging.
        let cancelledTask = Task {
            try await URLSessionWebSocketTransport.awaitPing(timeoutNanoseconds: 5_000_000_000) { _ in }
        }
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
            Issue.record("Expected CancellationError for cancelled ping task")
        } catch is CancellationError {
            // Expected
        }

        // 2. Unanswered pong triggers watchdog URLError(.timedOut) cleanly.
        do {
            try await URLSessionWebSocketTransport.awaitPing(timeoutNanoseconds: 60_000_000) { _ in }
            Issue.record("Expected URLError(.timedOut) when pong never arrives")
        } catch let err as URLError {
            #expect(err.code == .timedOut)
        }

        // 3. Normal pong resolves cleanly even if callback fires twice.
        try await URLSessionWebSocketTransport.awaitPing(timeoutNanoseconds: 5_000_000_000) { done in
            done(nil)
            done(URLError(.cannotConnectToHost))
        }
    }

    @Test("Sibling effort variant with empty efforts list marks passEffort false")
    func siblingVariantWithoutDeclaredEffortsSkipsEffortParam() {
        let low = ModelOptionItem(
            model: "custom-model-low",
            displayName: "Custom Low",
            modelConfigId: "conn-1",
            efforts: [],
            defaultEffort: nil
        )
        let high = ModelOptionItem(
            model: "custom-model-high",
            displayName: "Custom High",
            modelConfigId: "conn-1",
            efforts: ["high"],
            defaultEffort: "high"
        )
        let state = SessionModelSelectionState(
            selectedModelConfigId: "conn-1",
            selectedModel: "custom-model-high",
            selectedEffort: "high",
            defaultModelConfigId: "conn-1",
            defaultModel: "custom-model-high",
            defaultEffort: "high",
            options: [low, high]
        )
        let lowTarget = state.effortSwitchTargets.first { $0.effort == "low" }
        let highTarget = state.effortSwitchTargets.first { $0.effort == "high" }
        #expect(lowTarget?.passEffort == false)
        #expect(highTarget?.passEffort == true)
    }

    @Test("1M-suffixed active model (e.g. gemini-4-neon-high[1m]) resolves sibling variants and nil defaultEffort falls back cleanly")
    func oneMillionContextSuffixResolvesSiblingVariants() {
        let low = ModelOptionItem(model: "gemini-4-neon-low", displayName: "Neon Low", modelConfigId: "conn-neon", efforts: ["low"], defaultEffort: nil)
        let med = ModelOptionItem(model: "gemini-4-neon-medium", displayName: "Neon Medium", modelConfigId: "conn-neon", efforts: ["medium"], defaultEffort: nil)
        let high = ModelOptionItem(model: "gemini-4-neon-high", displayName: "Neon High", modelConfigId: "conn-neon", efforts: ["high"], defaultEffort: nil)

        let state = SessionModelSelectionState(
            selectedModelConfigId: "conn-neon",
            selectedModel: "gemini-4-neon-high[1m]",
            selectedEffort: nil,
            defaultModelConfigId: nil,
            defaultModel: nil,
            defaultEffort: nil,
            options: [low, med, high]
        )
        #expect(state.effectiveEffort == "high")
        #expect(state.effortSwitchTargets.map(\.effort) == ["low", "medium", "high"])
        #expect(state.effortSwitchTargets.first(where: \.isCurrent)?.effort == "high")
    }

    @Test("Custom model with unknown efforts (effortsSource == none) exposes all 5 canonical effort levels")
    func unknownEffortsSourceExposesCanonicalLevels() {
        let custom = ModelOptionItem(
            model: "deepseek-flash",
            displayName: "DeepSeek Flash",
            modelConfigId: "conn-ds",
            efforts: [],
            defaultEffort: nil,
            effortsSource: "none"
        )
        let state = SessionModelSelectionState(
            selectedModelConfigId: "conn-ds",
            selectedModel: "deepseek-flash",
            selectedEffort: nil,
            defaultModelConfigId: nil,
            defaultModel: nil,
            defaultEffort: nil,
            options: [custom]
        )
        #expect(state.effortSwitchTargets.map(\.effort) == ["low", "medium", "high", "xhigh", "max"])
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
