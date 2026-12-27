import Foundation
import HappyClawChatUI
import Testing
@testable import HappyClawFeatures

@Suite("Chat UI polish regressions")
struct ChatUIPolishTests {
    @Test("Bare English error phrases in the chat banner are shown as Chinese explanations")
    func bannerTextIsReadable() {
        #expect(ChatErrorText.display("not found") == ChatErrorText.unreachable)
        #expect(ChatErrorText.display("Not Found") == ChatErrorText.unreachable)
        #expect(ChatErrorText.display(" 404 Not Found ") == ChatErrorText.unreachable)
        #expect(ChatErrorText.display(HTTPURLResponse.localizedString(forStatusCode: 404)) != "not found")
        #expect(ChatErrorText.display("internal server error") == "服务器出错了，请稍后重试。")
        #expect(ChatErrorText.display("") == "出了点问题，请稍后重试。")
        // Already-explained messages pass through untouched.
        #expect(ChatErrorText.display("会话不存在或已被删除") == "会话不存在或已被删除")
        // Unknown English keeps the original wording behind a Chinese explanation.
        #expect(ChatErrorText.display("model quota exceeded for this hour") == "请求失败：model quota exceeded for this hour")
        #expect(ChatErrorText.display("Unauthorized") == "登录已过期，请重新登录。")
    }

    @Test("An empty conversation whose history failed to load shows a failure state, not the welcome hero")
    func emptyConversationLoadFailure() {
        #expect(ChatEmptySurface.resolve(chatError: nil) == .hero)
        #expect(ChatEmptySurface.resolve(chatError: "  ") == .hero)
        #expect(ChatEmptySurface.resolve(chatError: "not found") == .loadFailed("not found"))
    }

    @Test("A send that clears the binding mid-composition discards the IME composition instead of keeping the pinyin")
    func imeCompositionDroppedOnExternalClear() {
        // Sent while composing: binding cleared, field still shows the marked pinyin.
        #expect(HCComposerIMEPolicy.externalUpdate(boundText: "", fieldText: "ni hao", lastSyncedText: "ni hao", hasMarkedText: true)
            == .apply(discardComposition: true))
        // Session switch while composing: the other session's draft replaces the composition.
        #expect(HCComposerIMEPolicy.externalUpdate(boundText: "另一个草稿", fieldText: "zh", lastSyncedText: "zh", hasMarkedText: true)
            == .apply(discardComposition: true))
        // Field ahead of a binding that has not caught up yet: leave the IME alone.
        #expect(HCComposerIMEPolicy.externalUpdate(boundText: "你", fieldText: "你h", lastSyncedText: "你", hasMarkedText: true) == .keep)
        // In sync, or no composition: ordinary behaviour.
        #expect(HCComposerIMEPolicy.externalUpdate(boundText: "a", fieldText: "a", lastSyncedText: "", hasMarkedText: true) == .keep)
        #expect(HCComposerIMEPolicy.externalUpdate(boundText: "", fieldText: "abc", lastSyncedText: "abc", hasMarkedText: false)
            == .apply(discardComposition: false))
    }
}
