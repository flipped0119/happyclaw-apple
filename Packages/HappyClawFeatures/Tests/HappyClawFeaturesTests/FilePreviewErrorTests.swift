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
    @Test func otherErrorsKeepTheirDescription() {
        let error = HappyClawAPIError.serverError(status: 500, message: "boom", code: nil)
        #expect(WorkspaceFileErrorText.message(for: error) == error.localizedDescription)
    }
}
