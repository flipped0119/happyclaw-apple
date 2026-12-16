import CoreGraphics
import Foundation
import HappyClawKit
import Testing
@testable import HappyClawFeatures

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

        let longCJK = String(repeating: "测试长文本输入性能", count: 60) // 540 CJK chars -> > 6 lines at 340pt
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

    @Test("HCComposerPagePolicy.offersPage detects line/char thresholds cleanly with CRLF and short drafts")
    func pagePolicyEarlyExitsCorrectly() {
        #expect(!HCComposerPagePolicy.offersPage("line1\nline2\nline3"))
        #expect(HCComposerPagePolicy.offersPage("line1\nline2\nline3\nline4"))
        #expect(HCComposerPagePolicy.offersPage("a\r\nb\r\nc\r\nd"))
        #expect(!HCComposerPagePolicy.offersPage(String(repeating: "a", count: 159)))
        #expect(HCComposerPagePolicy.offersPage(String(repeating: "a", count: 160)))
    }

    @Test("Autocomplete visibility requires active composer, honors Escape dismissal, and caps height above phone keyboard")
    func autocompletePolicyVisibilityAndHeight() throws {
        let slash = try #require(ComposerAutocompleteTrigger.detect(in: "/cl"))
        let file = try #require(ComposerAutocompleteTrigger.detect(in: "see @read"))

        #expect(ComposerAutocompletePolicy.isVisible(trigger: slash, dismissedKey: nil, isComposerActive: true))
        #expect(!ComposerAutocompletePolicy.isVisible(trigger: slash, dismissedKey: nil, isComposerActive: false))
        #expect(!ComposerAutocompletePolicy.isVisible(trigger: slash, dismissedKey: slash.dismissKey, isComposerActive: true))
        // Typing a different query re-opens the menu.
        #expect(ComposerAutocompletePolicy.isVisible(trigger: file, dismissedKey: slash.dismissKey, isComposerActive: true))

        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: true, isPhone: true) == 168)
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: false, isPhone: true) == 220)
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: true, isPhone: false) == 220)
    }

    @Test("APNsNotificationPromptPolicy distinguishes never-asked (.notDetermined) from denied")
    func apnsPromptPolicySeparatesNotDeterminedFromDenied() {
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .notDetermined) == .requestPermission)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .unknown) == .requestPermission)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .denied) == .openSystemSettings)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .authorized) == .resyncToken)
        #expect(APNsPushCenter.NotificationPromptPolicy.primaryAction(for: .provisional) == .resyncToken)

        #expect(APNsPushCenter.NotificationPromptPolicy.guidanceText(for: .notDetermined)?.contains("尚未开启") == true)
        #expect(APNsPushCenter.NotificationPromptPolicy.guidanceText(for: .denied)?.contains("系统设置") == true)
        #expect(APNsPushCenter.NotificationPromptPolicy.guidanceText(for: .authorized) == nil)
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
    }
}
