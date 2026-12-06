import Foundation

public enum HCUsageWaitText {
    public static func message(resumeAt: String, now: Date = Date()) -> String {
        let iso = ISO8601DateFormatter()
        var date = iso.date(from: resumeAt)
        if date == nil { iso.formatOptions.insert(.withFractionalSeconds); date = iso.date(from: resumeAt) }
        guard let date else { return "已达用量上限，等待恢复" }
        let minutes = max(0, Int(ceil(date.timeIntervalSince(now) / 60)))
        if minutes == 0 { return "已达用量上限，预计即将继续" }
        let text = minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分钟" : "\(minutes) 分钟"
        return "已达用量上限，预计 \(text) 后继续"
    }
}
