import Foundation
import HappyClawKit

/// The files API answers in English ("File not found"); the preview shows what it means instead.
public enum WorkspaceFileErrorText {
    public static func message(for error: Error) -> String {
        if let apiErr = error as? HappyClawAPIError, apiErr.statusCode == 404 {
            return "文件已被移动或删除，或不在当前工作区目录里。"
        }
        return generic(for: error)
    }

    /// 其他请求的兜底：服务端英文原话（如 "File not found"）不直接给用户看。
    public static func generic(for error: Error) -> String {
        guard let apiErr = error as? HappyClawAPIError else { return error.localizedDescription }
        // 服务端已经用中文说明的 4xx（如「只读工作区」）比通用文案更具体，原样展示。
        // 系统状态码短语（中文设备上也是中文）不算服务端说明。
        if case let .serverError(status, message, _, _, _) = apiErr,
           (400..<500).contains(status), status != 401,
           message != HTTPURLResponse.localizedString(forStatusCode: status),
           message.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
            return message
        }
        switch apiErr.statusCode {
        case 404: return "内容不存在或已被删除，请刷新后再试。"
        case 401: return "登录已失效，请重新登录。"
        case 403: return "没有权限执行这个操作。"
        case .some(500...): return "服务器出错了，请稍后再试。"
        default: return error.localizedDescription
        }
    }
}
