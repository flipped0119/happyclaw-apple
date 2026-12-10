import Foundation
import Testing
@testable import HappyClawFeatures

@Suite("Composer input: large paste & keyboard frame (RFC-0003 F4.2/F4.3)")
struct ComposerInputPolicyTests {
    @Test("large paste collapses above 3000 UTF-16 units or 16 KB")
    func pasteThresholds() {
        #expect(!HCComposerPastePolicy.shouldCollapse(String(repeating: "a", count: 3000)))
        #expect(HCComposerPastePolicy.shouldCollapse(String(repeating: "a", count: 3001)))
        // 2000 CJK chars: 2000 UTF-16 units but 6000 bytes — stays inline.
        #expect(!HCComposerPastePolicy.shouldCollapse(String(repeating: "中", count: 2000)))
        // 2800 four-byte emoji: 5600 UTF-16 units — collapses.
        #expect(HCComposerPastePolicy.shouldCollapse(String(repeating: "😀", count: 2800)))
    }

    @Test("merge keeps typed text first and drops empty parts")
    func merge() {
        #expect(HCComposerPastePolicy.merge(text: " 看下这个 ", blocks: ["log\n", ""]) == "看下这个\n\nlog")
        #expect(HCComposerPastePolicy.merge(text: "", blocks: ["a", "b"]) == "a\n\nb")
    }

    @Test("preview uses the first non-empty line, clipped")
    func preview() {
        #expect(HCComposerPastePolicy.preview("\n  \nfirst line\nsecond") == "first line")
        #expect(HCComposerPastePolicy.preview(String(repeating: "x", count: 80)).count == 61)
    }

    @Test("only a full-width bottom-docked keyboard covers the composer")
    func keyboardFrame() {
        let window = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        #expect(HCKeyboardFramePolicy.coversComposer(endFrame: CGRect(x: 0, y: 1000, width: 1024, height: 366), windowBounds: window))
        // Hardware-keyboard shortcut bar.
        #expect(!HCKeyboardFramePolicy.coversComposer(endFrame: CGRect(x: 0, y: 1311, width: 1024, height: 55), windowBounds: window))
        // iPad floating keyboard.
        #expect(!HCKeyboardFramePolicy.coversComposer(endFrame: CGRect(x: 300, y: 700, width: 320, height: 260), windowBounds: window))
        // Off-screen (dismissed).
        #expect(!HCKeyboardFramePolicy.coversComposer(endFrame: CGRect(x: 0, y: 1366, width: 1024, height: 366), windowBounds: window))
        // Stage Manager: window shorter than the screen; the docked keyboard ends below the window.
        let staged = CGRect(x: 0, y: 0, width: 700, height: 900)
        #expect(HCKeyboardFramePolicy.coversComposer(endFrame: CGRect(x: -100, y: 700, width: 1024, height: 366), windowBounds: staged))
        #expect(!HCKeyboardFramePolicy.coversComposer(endFrame: CGRect(x: 100, y: 500, width: 320, height: 260), windowBounds: staged))
    }
}
