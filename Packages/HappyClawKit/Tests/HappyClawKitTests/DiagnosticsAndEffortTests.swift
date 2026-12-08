import Foundation
import Testing
@testable import HappyClawKit

@Suite("WebSocket Ping & Sibling Effort Variants")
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
}
