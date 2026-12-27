import Foundation
import HappyClawChatUI
import HappyClawKit
import Testing
@testable import HappyClawFeatures
import HappyClawCore

@Suite("File preview errors")
struct FilePreviewErrorTests {
    @Test func notFoundIsExplainedInChinese() {
        let error = HappyClawAPIError.serverError(status: 404, message: "File not found", code: nil)
        let message = WorkspaceFileErrorText.message(for: error)
        #expect(message == "文件已被移动或删除，或不在当前工作区目录里。")
        #expect(!message.contains("File not found"))
    }
    @Test func serverErrorsAreExplainedInChinese() {
        let error = HappyClawAPIError.serverError(status: 500, message: "boom", code: nil)
        #expect(WorkspaceFileErrorText.message(for: error) == "服务器出错了，请稍后再试。")
    }
    @Test func genericNotFoundHidesServerWording() {
        let error = HappyClawAPIError.serverError(status: 404, message: "File not found", code: nil)
        #expect(WorkspaceFileErrorText.generic(for: error) == "内容不存在或已被删除，请刷新后再试。")
    }
    @Test func chineseServerExplanationIsShownAsIs() {
        let error = HappyClawAPIError.serverError(status: 403, message: "只读工作区，不能修改文件", code: nil)
        #expect(WorkspaceFileErrorText.generic(for: error) == "只读工作区，不能修改文件")
        let conflict = HappyClawAPIError.serverError(status: 499, message: "文件已存在", code: nil)
        #expect(WorkspaceFileErrorText.generic(for: conflict) == "文件已存在")
    }
    @Test func chineseTextOutsideClientErrorsIsNotPassedThrough() {
        let unauthorized = HappyClawAPIError.serverError(status: 401, message: "会话过期", code: nil)
        #expect(WorkspaceFileErrorText.generic(for: unauthorized) == "登录已失效，请重新登录。")
        let server = HappyClawAPIError.serverError(status: 500, message: "内部错误", code: nil)
        #expect(WorkspaceFileErrorText.generic(for: server) == "服务器出错了，请稍后再试。")
        let redirect = HappyClawAPIError.serverError(status: 399, message: "已迁移", code: nil)
        #expect(WorkspaceFileErrorText.generic(for: redirect) == redirect.localizedDescription)
    }
    @Test func systemStatusPhraseKeepsCraftedText() {
        // 中文设备上系统状态码短语是中文，不能当成服务端说明。
        let phrase = HTTPURLResponse.localizedString(forStatusCode: 404)
        let error = HappyClawAPIError.serverError(status: 404, message: phrase, code: nil)
        #expect(WorkspaceFileErrorText.generic(for: error) == "内容不存在或已被删除，请刷新后再试。")
        let empty = HappyClawAPIError.serverError(status: 403, message: "", code: nil)
        #expect(WorkspaceFileErrorText.generic(for: empty) == "没有权限执行这个操作。")
    }
    @Test func platformHubShowsOnlyItsOwnErrors() {
        // 文件预览的错误以文件目标 id 为键写进 domainErrors，不能出现在平台中心。
        let errors = [
            PlatformDomainKey.inboxQuestions: "部分会话提问同步失败",
            "file:web:home/notes.md": "文件已被移动或删除",
            PlatformDomainKey.workItems: "加载工作项失败",
        ]
        #expect(PlatformHubView.overviewErrorKeys(in: errors) == [PlatformDomainKey.workItems, PlatformDomainKey.inboxQuestions])
        #expect(PlatformHubView.overviewErrorKeys(in: ["file:web:home/notes.md": "x"]).isEmpty)
    }
}
