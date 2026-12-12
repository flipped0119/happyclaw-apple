import Foundation

extension HappyClawAPIClient {
    /// Message for an error response whose body carries no usable text (empty, HTML from a
    /// reverse proxy, or not UTF-8). The bare system phrase ("not found") told the user nothing:
    /// a body-less 404 almost always comes from the gateway in front of HappyClaw while the
    /// service restarts, because HappyClaw itself answers every API 404 with JSON or plain text.
    static func fallbackErrorMessage(status: Int) -> String {
        switch status {
        case 404: return "服务器暂时无法访问（网关返回 404），服务可能正在重启，请稍后重试。"
        case 403: return "没有权限执行这个操作。"
        case 408, 504: return "服务器响应超时，请稍后重试。"
        case 429: return "请求过于频繁，请稍后再试。"
        case 502, 503: return "服务器暂时无法访问（\(status)），服务可能正在重启，请稍后重试。"
        case 500...: return "服务器出错了（\(status)），请稍后重试。"
        default: return "请求失败（\(status)），请稍后重试。"
        }
    }
}
