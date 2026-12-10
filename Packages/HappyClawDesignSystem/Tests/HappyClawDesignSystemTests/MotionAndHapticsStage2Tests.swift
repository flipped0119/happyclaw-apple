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
        }
    }

    @Test("HCTactileButtonStyle variants route through semantic HCMotion tactile tokens")
    func tactileButtonVariantTokens() {
        #expect(HCTactileButtonStyle.Variant.icon.pressAnimation == HCMotion.tactileIcon)
        #expect(HCTactileButtonStyle.Variant.capsule.pressAnimation == HCMotion.tactilePress)
        #expect(HCTactileButtonStyle.Variant.card.pressAnimation == HCMotion.tactilePress)
    }

    #if DEBUG
    @Test("HCHaptics single entry point suppresses feedback when disabled and emits exact event sequence when enabled")
    @MainActor
    func hapticsPreferenceGating() {
        let originalEnabled = HCHaptics.isEnabled
        let originalSink = HCHaptics.feedbackSinkForTesting
        defer {
            HCHaptics.isEnabled = originalEnabled
            HCHaptics.feedbackSinkForTesting = originalSink
        }

        var recorded: [HCHaptics.FeedbackEvent] = []
        HCHaptics.feedbackSinkForTesting = { event in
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
        #expect(recorded.isEmpty)

        HCHaptics.isEnabled = true
        HCHaptics.selection()
        HCHaptics.light()
        HCHaptics.soft()
        HCHaptics.medium()
        HCHaptics.success()
        HCHaptics.warning()
        HCHaptics.error()
        #expect(recorded == [
            .selection,
            .light,
            .soft,
            .medium,
            .success,
            .warning,
            .error,
        ])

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
