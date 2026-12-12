import Foundation
import Testing
@testable import HappyClawFeatures
#if canImport(UIKit)
import UIKit
#endif

@Suite("Composer typing: newline on Return, roomy field, taps reach the text")
struct ComposerTypingTests {
    @Test("on-screen Return inserts a newline; sending is the button or ⌘↩")
    func touchReturnInsertsNewline() {
        #expect(HCComposerLayoutPolicy.touchReturnKeySends == false)
    }

    @Test("text area is at least two body lines tall and padded")
    func roomyField() {
        let insets = HCComposerLayoutPolicy.composerTextInsets
        #expect(insets.top + insets.bottom >= 20)
        #expect(insets.leading >= 14)
        #expect(HCComposerLayoutPolicy.composerTextMinHeight(isKeyboardActive: true, hasQueuedItems: false) >= 44)
    }

    #if canImport(UIKit)
    @MainActor
    @Test("a tap inside the editable composer never reaches the conversation tap resigner")
    func tapInsideTextViewIsIgnored() {
        let textView = UITextView()
        let inner = UIView()
        textView.addSubview(inner)
        #expect(ChatConversationTapResigner.Coordinator.isInsideEditableText(inner))
        textView.isEditable = false
        #expect(!ChatConversationTapResigner.Coordinator.isInsideEditableText(inner))
        #expect(!ChatConversationTapResigner.Coordinator.isInsideEditableText(UIView()))
    }
    #endif
}
