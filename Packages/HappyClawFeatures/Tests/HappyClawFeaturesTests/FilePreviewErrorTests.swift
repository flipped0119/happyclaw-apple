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
        #expect(PlatformHubView.overviewErrorKeys == ["workItems", "inboxQuestions"])
        #expect(!PlatformHubView.overviewErrorKeys.contains { $0.contains("/") || $0.hasPrefix("file") })
    }
}
