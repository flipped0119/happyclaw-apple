import Foundation
import Testing
@testable import HappyClawFeatures

/// #188: pasting into the composer input turns pasteboard images into attachments.
struct ComposerImagePastePolicyTests {
    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    @Test func textOnlyPasteFallsThroughToTextView() {
        let decision = HCComposerImagePastePolicy.decide(imageData: [], fileURLs: [], existingAttachmentCount: 0)
        #expect(decision == .pasteText)
    }

    @Test func imagePasteBecomesAttachment() {
        let decision = HCComposerImagePastePolicy.decide(imageData: [png], fileURLs: [], existingAttachmentCount: 0)
        #expect(decision == .attach(images: [png], dropped: 0))
    }

    /// Image plus text (e.g. browser "copy image" also writes the URL): the image wins, text is dropped.
    /// Image+text clipboard: text never enters the decision, so the image wins and the text is dropped.
    @Test func imageWithTextAttachesImageOnly() {
        let decision = HCComposerImagePastePolicy.decide(imageData: [png], fileURLs: [], existingAttachmentCount: 3)
        #expect(decision == .attach(images: [png], dropped: 0))
    }

    @Test func imageFileURLsAreReadAndNonImagesIgnored() {
        let image = URL(fileURLWithPath: "/tmp/shot.PNG")
        let doc = URL(fileURLWithPath: "/tmp/notes.txt")
        var reads: [URL] = []
        let decision = HCComposerImagePastePolicy.decide(
            imageData: [], fileURLs: [doc, image], existingAttachmentCount: 0,
            readFile: { reads.append($0); return Data([1, 2, 3]) }
        )
        #expect(decision == .attach(images: [Data([1, 2, 3])], dropped: 0))
        #expect(reads == [image])
    }

    @Test func nonImageFilesPasteAsText() {
        let decision = HCComposerImagePastePolicy.decide(
            imageData: [], fileURLs: [URL(fileURLWithPath: "/tmp/a.pdf")], existingAttachmentCount: 0,
            readFile: { _ in Data([1]) }
        )
        #expect(decision == .pasteText)
    }

    @Test func respectsTenAttachmentLimit() {
        let many = Array(repeating: png, count: 5)
        #expect(HCComposerImagePastePolicy.decide(imageData: many, fileURLs: [], existingAttachmentCount: 7)
            == .attach(images: Array(repeating: png, count: 3), dropped: 2))
        #expect(HCComposerImagePastePolicy.decide(imageData: [png], fileURLs: [], existingAttachmentCount: 10) == .full)
    }

    @Test func unreadableImageFileFallsBackToText() {
        let decision = HCComposerImagePastePolicy.decide(
            imageData: [], fileURLs: [URL(fileURLWithPath: "/tmp/gone.jpg")], existingAttachmentCount: 0,
            readFile: { _ in nil }
        )
        #expect(decision == .pasteText)
    }

    #if os(macOS)
    @Test func onlyPlainCommandVIsPasteShortcut() {
        #expect(HCComposerImagePastePolicy.isPasteShortcut(characters: "v", modifiers: .command))
        #expect(HCComposerImagePastePolicy.isPasteShortcut(characters: "V", modifiers: [.command, .capsLock]))
        #expect(!HCComposerImagePastePolicy.isPasteShortcut(characters: "v", modifiers: [.command, .shift, .option]))
        #expect(!HCComposerImagePastePolicy.isPasteShortcut(characters: "v", modifiers: []))
        #expect(!HCComposerImagePastePolicy.isPasteShortcut(characters: "c", modifiers: .command))
    }
    #endif
}
