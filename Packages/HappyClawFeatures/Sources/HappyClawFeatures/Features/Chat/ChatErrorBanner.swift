import Foundation
import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens

/// `chatError` 收的是各条链路的原话：服务端英文（"not found"）、系统状态码短语，或已是中文的说明。
/// 横幅只展示用户看得懂的那一种。
enum ChatErrorText {
    static let unreachable = "服务器暂时无法访问，服务可能正在重启，请稍后重试。"

    static func display(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "出了点问题，请稍后重试。" }
        if containsCJK(trimmed) { return trimmed }
        let normalized = trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        if let mapped = bareEnglish[normalized] { return mapped }
        // 系统状态码短语（例如英文设备上的 "not found"、"service unavailable"）。
        for status in [400, 403, 404, 408, 429, 500, 502, 503, 504]
        where normalized == HTTPURLResponse.localizedString(forStatusCode: status).lowercased() {
            return bareEnglish[statusKey(status)] ?? unreachable
        }
        if normalized.contains("unauthorized") || normalized.hasPrefix("401") {
            return "登录已过期，请重新登录。"
        }
        // 其余英文原话（多半来自上游）保留，但加上中文说明，用户至少知道是请求失败了。
        return "请求失败：\(trimmed)"
    }

    private static func statusKey(_ status: Int) -> String {
        switch status {
        case 403: "forbidden"
        case 404: "not found"
        case 408, 504: "gateway timeout"
        case 429: "too many requests"
        case 500: "internal server error"
        default: "service unavailable"
        }
    }

    private static let bareEnglish: [String: String] = [
        "not found": unreachable,
        "404 not found": unreachable,
        "bad gateway": unreachable,
        "service unavailable": unreachable,
        "gateway timeout": "服务器响应超时，请稍后重试。",
        "request timeout": "服务器响应超时，请稍后重试。",
        "internal server error": "服务器出错了，请稍后重试。",
        "forbidden": "没有权限执行这个操作。",
        "too many requests": "请求过于频繁，请稍后再试。",
        "bad request": "请求无效，请刷新后重试。",
    ]

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }
}

/// 消息列表末尾的错误横幅：可以关掉，也可以重试（重连并重新同步当前会话）。
struct ChatErrorBanner: View {
    let message: String

    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                Text(ChatErrorText.display(message))
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    store.chatError = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .frame(minWidth: 32, minHeight: 32)
                .accessibilityLabel("关闭错误提示")
            }
            HStack(spacing: 12) {
                Button("重试") {
                    store.chatError = nil
                    Task { await store.reconnectChat() }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(palette.danger)
                if store.hasUnrecoverableOutboxError {
                    Button("丢弃无法恢复的待发消息", role: .destructive) {
                        store.discardUnrecoverableOutbox()
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .tint(palette.danger)
                }
            }
        }
        .foregroundStyle(palette.danger)
        .padding(.leading, 12)
        .padding(.vertical, 8)
        .padding(.trailing, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.danger.opacity(0.10)))
        .accessibilityIdentifier("chat-error-banner")
    }
}
