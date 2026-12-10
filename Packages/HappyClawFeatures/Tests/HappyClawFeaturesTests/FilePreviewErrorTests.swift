import Foundation
import HappyClawKit
import Testing
@testable import HappyClawFeatures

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
