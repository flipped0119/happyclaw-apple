import SwiftUI
#if os(macOS)
import AppKit
#endif
import Testing
@testable import HappyClawDesignSystem

@Suite("HCMotion & HCHaptics Stage 2 (#141)", .serialized)
struct MotionAndHapticsStage2Tests {
    @Test("HCMotion.resolve collapses every semantic animation token to HCMotion.reduced when Reduce Motion is enabled")
    func motionResolveHonorsReduceMotion() {
        let tokens: [Animation] = [
            HCMotion.quick,
            HCMotion.snappy,
            HCMotion.smooth,
            HCMotion.bouncy,
            HCMotion.composerChrome,
            HCMotion.tactileIcon,
            HCMotion.tactilePress,
            HCMotion.zoom,
            HCMotion.gestureReset,
            HCMotion.audioMeter,
            HCMotion.ambientOrbPulse,
            HCMotion.ambientDotPulse,
        ]

        for token in tokens {
            #expect(HCMotion.resolve(token, reduceMotion: true) == HCMotion.reduced)
            #expect(HCMotion.resolve(token, reduceMotion: false) == token)
            #expect(token != HCMotion.reduced)
        }

        // Core interactive physics springs remain distinct rather than aliasing one curve.
        #expect(HCMotion.quick != HCMotion.snappy)
        #expect(HCMotion.snappy != HCMotion.smooth)
        #expect(HCMotion.smooth != HCMotion.bouncy)
    }

    @Test("HCTactileButtonStyle variants route through semantic HCMotion tactile tokens")
    func tactileButtonVariantTokens() {
        #expect(HCTactileButtonStyle.Variant.icon.pressAnimation == HCMotion.tactileIcon)
        #expect(HCTactileButtonStyle.Variant.capsule.pressAnimation == HCMotion.tactilePress)
        #expect(HCTactileButtonStyle.Variant.card.pressAnimation == HCMotion.tactilePress)
        #expect(HCTactileButtonStyle.Variant.icon.pressAnimation != HCTactileButtonStyle.Variant.capsule.pressAnimation)
    }

    #if DEBUG
    @Test("HCHaptics single entry point never invokes sink when disabled and emits exact event sequence when enabled")
    @MainActor
    func hapticsPreferenceGating() {
        let originalEnabled = HCHaptics.isEnabled
        let originalSink = HCHaptics.feedbackSinkForTesting
        defer {
            HCHaptics.isEnabled = originalEnabled
            HCHaptics.feedbackSinkForTesting = originalSink
        }

        var sinkInvocationCount = 0
        var recorded: [HCHaptics.FeedbackEvent] = []
        HCHaptics.feedbackSinkForTesting = { event in
            sinkInvocationCount += 1
            recorded.append(event)
        }

        HCHaptics.isEnabled = false
        HCHaptics.selection()
        HCHaptics.light()
        HCHaptics.soft()
        HCHaptics.medium()
        HCHaptics.success()
        HCHaptics.warning()
        HCHaptics.error()
        #expect(sinkInvocationCount == 0)
        #expect(recorded.isEmpty)

        HCHaptics.isEnabled = true
        HCHaptics.selection()
        HCHaptics.light()
        HCHaptics.soft()
        HCHaptics.medium()
        HCHaptics.success()
        HCHaptics.warning()
        HCHaptics.error()
        #expect(sinkInvocationCount == 7)
        #expect(recorded == [
            .selection,
            .light,
            .soft,
            .medium,
            .success,
            .warning,
            .error,
        ])

        // Re-disabling mid-session suppresses subsequent triggers without invoking the sink.
        HCHaptics.isEnabled = false
        HCHaptics.medium()
        HCHaptics.selection()
        #expect(sinkInvocationCount == 7)

        #if os(macOS)
        #expect(HCHaptics.macFeedbackPattern(for: .light) == .alignment)
        #expect(HCHaptics.macFeedbackPattern(for: .soft) == .alignment)
        #expect(HCHaptics.macFeedbackPattern(for: .selection) == .alignment)
        #expect(HCHaptics.macFeedbackPattern(for: .medium) == .levelChange)
        #expect(HCHaptics.macFeedbackPattern(for: .warning) == .levelChange)
        #expect(HCHaptics.macFeedbackPattern(for: .error) == .levelChange)
        #expect(HCHaptics.macFeedbackPattern(for: .success) == .generic)
        #endif
    }
    #endif
}
