import Foundation
import HappyClawChatUI
import HappyClawFeatureSupport

extension SceneSession {
    /// Applies a paste decision. Returns false when the text view should paste normally.
    @discardableResult
    func applyComposerImagePaste(_ decision: HCComposerImagePastePolicy.Decision) -> Bool {
        switch decision {
        case .pasteText:
            return false
        case .full:
            store.showToast("单条消息最多附加 \(HCComposerImagePastePolicy.maxAttachments) 张图片")
            return true
        case let .attach(images, dropped):
            // The paste is consumed now; encoding runs off the main actor (RFC-0003 P0-6).
            let targetSessionKey = activeSessionKey
            let generation = store.loginGeneration
            Task {
                var added = 0
                for (index, data) in images.enumerated() {
                    let name = images.count == 1 ? "clipboard.png" : "clipboard-\(index + 1).png"
                    if let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: data, fileName: name) {
                        addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                        added += 1
                    }
                }
                if added == 0 {
                    store.showToast("剪贴板图片无法读取")
                } else if dropped > 0 {
                    store.showToast("已粘贴 \(added) 张图片，超出上限的 \(dropped) 张未添加")
                } else {
                    store.showToast(added == 1 ? "已粘贴剪贴板图片" : "已粘贴 \(added) 张图片")
                }
            }
            return true
        }
    }

    /// Reads the general pasteboard and attaches its images. Returns false for text-only content.
    @discardableResult
    func pasteComposerImagesFromPasteboard() -> Bool {
        let contents = HCPasteboardImageReader.read()
        return applyComposerImagePaste(HCComposerImagePastePolicy.decide(
            imageData: contents.imageData,
            fileURLs: contents.fileURLs,
            existingAttachmentCount: composerAttachments.count
        ))
    }
}
