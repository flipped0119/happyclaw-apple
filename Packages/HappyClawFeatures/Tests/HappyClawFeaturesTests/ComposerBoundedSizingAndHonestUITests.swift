import CoreGraphics
import HappyClawChatUI
import Foundation
import HappyClawKit
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

@Suite("Composer bounded sizing, autocomplete hosting, and honest status UI")
struct ComposerBoundedSizingAndHonestUITests {
    @Test("Long drafts short-circuit overflow sizing in O(1) with zero TextKit measurements")
    func longDraftShortCircuitsWithoutMeasurement() {
        var measurement = HCComposerTextMeasurement()
        var measureCalls = 0

        let longLatin = String(repeating: "hello world ", count: 350) // 4,200 chars
        let (latinHeight, latinScrolls) = measurement.resolvedHeight(
            text: longLatin,
            width: 340,
            lineHeight: 20,
            minHeight: 44,
            lineLimit: 6,
            pointSize: 17,
            verticalInset: 8
        ) {
            measureCalls += 1
            return 999
        }
        #expect(measureCalls == 0)
        #expect(latinScrolls == true)
        #expect(latinHeight == ceil(20 * 6 + 16))

        let longCJK = String(repeating: "测试长文本输入性能", count: 80) // 720 CJK chars -> > 6 lines at 340pt
        let (_, cjkScrolls) = measurement.resolvedHeight(
            text: longCJK,
            width: 340,
            lineHeight: 20,
            minHeight: 44,
            lineLimit: 6,
            pointSize: 17,
            verticalInset: 8
        ) {
            measureCalls += 1
            return 999
        }
        #expect(measureCalls == 0)
        #expect(cjkScrolls == true)

        let sixNewlines = "1\n2\n3\n4\n5\n6\n7"
        #expect(HCComposerTextMeasurement.isGuaranteedToOverflow(sixNewlines, width: 340, lineLimit: 6))

        // CRLF counts as one newline per line break, not two.
        let fiveCRLF = "1\r\n2\r\n3\r\n4\r\n5\r\n6"
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(fiveCRLF, width: 340, lineLimit: 6))
        let sixCRLF = "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7"
        #expect(HCComposerTextMeasurement.isGuaranteedToOverflow(sixCRLF, width: 340, lineLimit: 6))
    }

    @Test("Extreme/non-finite widths never trap Int(Double) and resolvedHeight matches resolve when minHeight > maxHeight")
    func extremeWidthsAndResolveParityAreCrashSafe() {
        let sample = String(repeating: "a", count: 5000)
        for badWidth: CGFloat in [.greatestFiniteMagnitude, .infinity, -.infinity, .nan, 0, -50, 1e20] {
            #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(sample, width: badWidth, lineLimit: 6))
            _ = HCComposerTextMeasurement.quantizedWidth(badWidth)
        }
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(sample, width: 340, lineLimit: 0))
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(sample, width: 340, lineLimit: 100_000))
        #expect(HCComposerTextMeasurement.isGuaranteedToOverflow(sample, width: 340, lineLimit: 8, pointSize: 0))
        #expect(HCComposerTextMeasurement.isGuaranteedToOverflow(sample, width: 340, lineLimit: 8, pointSize: 53)) // AX5

        // Parity with resolve() when minHeight > maxHeight (e.g. single-line capsule).
        var measurement = HCComposerTextMeasurement()
        let direct = HCComposerTextMeasurement.resolve(fitting: 100, lineHeight: 20, minHeight: 44, lineLimit: 1, verticalInset: 0)
        let bounded = measurement.resolvedHeight(
            text: "line1\nline2",
            width: 340,
            lineHeight: 20,
            minHeight: 44,
            lineLimit: 1,
            verticalInset: 0
        ) { 100 }
        #expect(bounded == direct)
    }

    @Test("Emoji ZWJ, variation selectors, half-width katakana, and narrow Latin at xSmall never falsely short-circuit")
    func unicodeAndNarrowLatinDoNotFalselyOverflow() {
        // 39 family emoji (~2.5 lines on 340pt) must NOT trigger 6-line overflow short-circuit.
        let families = String(repeating: "👨‍👩‍👧‍👦", count: 39)
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(families, width: 340, lineLimit: 6, pointSize: 17))

        let heartsWithVS = String(repeating: "❤️", count: 80)
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(heartsWithVS, width: 340, lineLimit: 6, pointSize: 17))

        let halfWidthKatakana = String(repeating: "ｱｲｳｴｵ", count: 50) // 250 half-width chars
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(halfWidthKatakana, width: 340, lineLimit: 6, pointSize: 17))

        // Narrow Latin at xSmall (14pt) within 6 lines must remain exact-measured.
        let narrowLatin = String(repeating: "il.", count: 160) // 480 narrow chars (~4.5 lines at 14pt/340pt)
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(narrowLatin, width: 340, lineLimit: 6, pointSize: 14))
    }

    @Test("Short and medium drafts use exact cached measurement with half-point width quantization")
    func shortDraftUsesQuantizedCache() {
        var measurement = HCComposerTextMeasurement()
        var measureCalls = 0

        let first = measurement.resolvedHeight(
            text: "简短消息",
            width: 340.12,
            lineHeight: 20,
            minHeight: 44,
            lineLimit: 6,
            pointSize: 17,
            verticalInset: 8
        ) {
            measureCalls += 1
            return 36
        }
        let subpixelJitter = measurement.resolvedHeight(
            text: "简短消息",
            width: 340.18,
            lineHeight: 20,
            minHeight: 44,
            lineLimit: 6,
            pointSize: 17,
            verticalInset: 8
        ) {
            measureCalls += 1
            return 36
        }
        #expect(measureCalls == 1)
        #expect(first.height == 44 && !first.scrolls)
        #expect(subpixelJitter.height == 44 && !subpixelJitter.scrolls)
    }

    @Test("pendingEndEditingSync suppresses focus bounce while resignFirstResponder settles")
    func pendingEndEditingPreventsFocusBounce() {
        #expect(!HCComposerFocusPolicy.needsSync(
            wantsFocus: true,
            isFirstResponder: false,
            inWindow: true,
            wantsScroll: nil,
            isScrollEnabled: false,
            pendingEndEditingSync: true
        ))
        // Scroll enablement updates still sync even while end-editing is settling.
        #expect(HCComposerFocusPolicy.needsSync(
            wantsFocus: true,
            isFirstResponder: false,
            inWindow: true,
            wantsScroll: true,
            isScrollEnabled: false,
            pendingEndEditingSync: true
        ))
        // Once end-editing finishes syncing, a genuine focus request is honored normally.
        #expect(HCComposerFocusPolicy.needsSync(
            wantsFocus: true,
            isFirstResponder: false,
            inWindow: true,
            wantsScroll: nil,
            isScrollEnabled: false,
            pendingEndEditingSync: false
        ))
    }

    #if canImport(UIKit)
    @MainActor
    @Test("Coordinator auto-clears pendingEndEditingSync on next turn so same-frame re-focus never deadlocks")
    func coordinatorAutoClearsPendingEndEditingOnSameFrameRefocus() async {
        var text = ""
        var focused = true
        let view = HCComposerTextView(
            text: Binding(get: { text }, set: { text = $0 }),
            isFocused: Binding(get: { focused }, set: { focused = $0 }),
            placeholder: "Ask",
            lineLimit: 6,
            minHeight: 44,
            textColor: .primary,
            placeholderColor: .secondary,
            returnKeySends: false,
            completionNavigationActive: false,
            onReturn: { false },
            onMoveCompletion: { _ in },
            onLargePaste: { _ in }
        )
        let coordinator = view.makeCoordinator()
        let uiView = HCComposerUITextView()
        uiView.coordinator = coordinator

        // Simulate resignFirstResponder firing textViewDidEndEditing, followed immediately by same-frame re-focus.
        coordinator.textViewDidEndEditing(uiView)
        #expect(coordinator.pendingEndEditingSync == true)
        #expect(focused == false)
        focused = true

        // On the next main-queue turn, pendingEndEditingSync must automatically clear so re-focus is never deadlocked.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(coordinator.pendingEndEditingSync == false)
    }

    @MainActor
    @Test("End-editing followed by begin-editing before the async turn neither syncs nor leaves the flag set")
    func endThenBeginEditingIsGuardedByGeneration() async {
        var text = ""
        var focused = true
        let view = HCComposerTextView(
            text: Binding(get: { text }, set: { text = $0 }),
            isFocused: Binding(get: { focused }, set: { focused = $0 }),
            placeholder: "Ask",
            lineLimit: 6,
            minHeight: 44,
            textColor: .primary,
            placeholderColor: .secondary,
            returnKeySends: false,
            completionNavigationActive: false,
            onReturn: { false },
            onMoveCompletion: { _ in },
            onLargePaste: { _ in }
        )
        let coordinator = view.makeCoordinator()
        let uiView = HCComposerUITextView()
        uiView.coordinator = coordinator
        coordinator.textViewDidEndEditing(uiView)
        let generationAfterEnd = coordinator.endEditingGeneration
        coordinator.textViewDidBeginEditing(uiView)
        #expect(coordinator.pendingEndEditingSync == false)
        #expect(coordinator.endEditingGeneration != generationAfterEnd)
        #expect(focused == true)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(coordinator.pendingEndEditingSync == false)
        #expect(focused == true)
    }
    #endif

    @Test("Dismissed autocomplete stays hidden only for the same token and resets on new trigger or blur")
    func dismissedKeyResetRules() throws {
        let key = try #require(ComposerAutocompleteTrigger.detect(in: "/cl")).dismissKey
        #expect(ComposerAutocompletePolicy.dismissedKey(afterTextChange: "/cl", current: key) == key)
        #expect(ComposerAutocompletePolicy.dismissedKey(afterTextChange: "/cle", current: key) == nil)
        #expect(ComposerAutocompletePolicy.dismissedKey(afterTextChange: "@cl", current: key) == nil)
        #expect(ComposerAutocompletePolicy.dismissedKey(afterTextChange: "plain", current: key) == nil)
        #expect(ComposerAutocompletePolicy.dismissedKey(afterTextChange: "/cl", current: nil) == nil)
        #expect(ComposerAutocompletePolicy.dismissedKey(afterFocusChange: true, current: key) == key)
        #expect(ComposerAutocompletePolicy.dismissedKey(afterFocusChange: false, current: key) == nil)
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: true, isCompactHeight: true) == 168)
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: false, isCompactHeight: true) == 220)
    }

    @Test("Thin/hair spaces never trigger the guaranteed-overflow short-circuit")
    func thinSpacesDoNotFalselyOverflow() {
        let hair = String(repeating: "\u{200A}", count: 700)
        let thin = String(repeating: "\u{2009}", count: 700)
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(hair, width: 320, lineLimit: 6, pointSize: 17))
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(thin, width: 320, lineLimit: 6, pointSize: 17))
        let arabic = String(repeating: "سلام ", count: 30)
        #expect(!HCComposerTextMeasurement.isGuaranteedToOverflow(arabic, width: 320, lineLimit: 6, pointSize: 17))
        #expect(HCComposerTextMeasurement.quantizedWidth(320.74) == 320.5)
        #expect(HCComposerTextMeasurement.quantizedWidth(320.5) == 320.5)
        #expect(HCComposerTextMeasurement.isGuaranteedToOverflow(String(repeating: "W ", count: 2000), width: 320, lineLimit: 6, pointSize: 17))
    }

    @Test("APNs auto-registers only when authorization transitions to granted")
    func apnsAutoEnableOnlyOnGrantTransition() {
        typealias P = APNsPushCenter.NotificationPromptPolicy
        #expect(P.shouldAutoEnable(from: .denied, to: .authorized))
        #expect(P.shouldAutoEnable(from: .notDetermined, to: .authorized))
        #expect(!P.shouldAutoEnable(from: .notDetermined, to: .provisional))
        #expect(!P.shouldAutoEnable(from: .unknown, to: .authorized))
        #expect(!P.shouldAutoEnable(from: .authorized, to: .authorized))
        #expect(!P.shouldAutoEnable(from: .provisional, to: .authorized))
        #expect(!P.shouldAutoEnable(from: .denied, to: .denied))
        #expect(!P.shouldAutoEnable(from: .authorized, to: .denied))
    }

    @Test("HCComposerPagePolicy.offersPage detects line/char thresholds cleanly with LF, CRLF, and lone CR")
    func pagePolicyEarlyExitsCorrectly() {
        #expect(!HCComposerPagePolicy.offersPage("line1\nline2\nline3"))
        #expect(HCComposerPagePolicy.offersPage("line1\nline2\nline3\nline4"))
        #expect(HCComposerPagePolicy.offersPage("a\r\nb\r\nc\r\nd"))
        #expect(HCComposerPagePolicy.offersPage("a\rb\rc\rd"))
        #expect(!HCComposerPagePolicy.offersPage(String(repeating: "a", count: 159)))
        #expect(HCComposerPagePolicy.offersPage(String(repeating: "a", count: 160)))
    }

    @Test("Autocomplete visibility requires composer focus, ignores empty slash for keys, and respects IME Escape")
    func autocompletePolicyVisibilityKeysAndIME() throws {
        let slash = try #require(ComposerAutocompleteTrigger.detect(in: "/cl"))
        let file = try #require(ComposerAutocompleteTrigger.detect(in: "see @read"))

        // Visibility strictly requires composer's own focus (not global keyboard visibility).
        #expect(ComposerAutocompletePolicy.isVisible(trigger: slash, dismissedKey: nil, isComposerFocused: true))
        #expect(!ComposerAutocompletePolicy.isVisible(trigger: slash, dismissedKey: nil, isComposerFocused: false))
        #expect(!ComposerAutocompletePolicy.isVisible(trigger: slash, dismissedKey: slash.dismissKey, isComposerFocused: true))
        #expect(ComposerAutocompletePolicy.isVisible(trigger: file, dismissedKey: slash.dismissKey, isComposerFocused: true))

        // Empty slash (e.g. exact `/clear` or `/unknown`) renders no overlay and intercepts neither arrows nor Escape.
        #expect(!ComposerAutocompletePolicy.rendersOverlay(trigger: slash, optionsCount: 0))
        #expect(!ComposerAutocompletePolicy.canNavigateChoices(trigger: slash, optionsCount: 0))
        #expect(!ComposerAutocompletePolicy.canDismissWithEscape(trigger: slash, optionsCount: 0, hasMarkedText: false))

        // Empty `.file` shows its empty-state banner (dismissible with Escape, but does NOT hijack Up/Down arrows).
        #expect(ComposerAutocompletePolicy.rendersOverlay(trigger: file, optionsCount: 0))
        #expect(!ComposerAutocompletePolicy.canNavigateChoices(trigger: file, optionsCount: 0))
        #expect(ComposerAutocompletePolicy.canDismissWithEscape(trigger: file, optionsCount: 0, hasMarkedText: false))

        // During IME marked-text composition, Escape is left to the IME.
        #expect(!ComposerAutocompletePolicy.canDismissWithEscape(trigger: slash, optionsCount: 3, hasMarkedText: true))
        #expect(ComposerAutocompletePolicy.canDismissWithEscape(trigger: slash, optionsCount: 3, hasMarkedText: false))

        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: true, isCompactHeight: true) == 168)
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: false, isCompactHeight: true) == 220)
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: true, isCompactHeight: false) == 220)
    }

    @MainActor
    @Test("APNsNotificationPromptPolicy distinguishes never-asked (.notDetermined) from denied and provides settings URL")
    func apnsPromptPolicySeparatesNotDeterminedFromDenied() {
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .notDetermined) == .requestPermission)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .unknown) == .requestPermission)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .denied) == .openSystemSettings)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .authorized) == .resyncToken)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .provisional) == .resyncToken)

        #expect(APNsPushCenter.NotificationPromptPolicy.guidanceText(for: .notDetermined)?.contains("尚未开启") == true)
        #expect(APNsPushCenter.NotificationPromptPolicy.guidanceText(for: .denied)?.contains("系统设置") == true)
        #expect(APNsPushCenter.NotificationPromptPolicy.guidanceText(for: .authorized) == nil)
        #expect(APNsPushCenter.NotificationPromptPolicy.systemNotificationSettingsURL != nil)
    }

    @Test("AutomationRunRecord distinguishes accepted, unconfirmed, skipped, and unknown phases honestly")
    func automationRunStatusLabelsAreHonest() {
        func makeRecord(_ status: String) -> AutomationRunRecord {
            AutomationRunRecord(id: "r1", status: status)
        }
        #expect(makeRecord("accepted").statusLabel == "已受理")
        #expect(makeRecord("running").statusLabel == "执行中")
        #expect(makeRecord("unconfirmed").statusLabel == "状态未确认")
        #expect(makeRecord("delivery_unknown").statusLabel == "状态未确认")
        #expect(makeRecord("owner_skipped").statusLabel == "已跳过")
        #expect(makeRecord("succeeded").statusLabel == "已完成")
        #expect(makeRecord("future_phase").statusLabel == "future_phase")
        #expect(makeRecord("accepted").isRunning)
        #expect(makeRecord("queued").isRunning)
        #expect(makeRecord("running").isRunning)
        #expect(!makeRecord("unconfirmed").isRunning && !makeRecord("unconfirmed").isFailure)
        #expect(!makeRecord("delivery_unknown").isRunning && !makeRecord("delivery_unknown").isFailure)
        #expect(!makeRecord("accepted").isFailure)
    }
}
