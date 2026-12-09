import Foundation
import HappyClawKit

/// The files API answers in English ("File not found"); the preview shows what it means instead.
enum WorkspaceFileErrorText {
    static func message(for error: Error) -> String {
        if let apiErr = error as? HappyClawAPIError, apiErr.statusCode == 404 {
            return "文件已被移动或删除，或不在当前工作区目录里。"
        }
        return error.localizedDescription
    }
}
