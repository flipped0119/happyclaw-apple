import Foundation

/// Reads a 5-field cron expression as Chinese, e.g. `0 9 * * 1-5` → `工作日 09:00`.
/// Idea from Hermex's CronScheduleHumanizer (MIT); written for HappyClaw. Nil when it can't.
public enum HCCronHumanizer {
    public static func describe(_ expression: String) -> String? {
        let f = expression.split(whereSeparator: \.isWhitespace).map(String.init)
        guard f.count == 5, f[3] == "*" else { return nil }
        let (mi, hr, dom, dow) = (f[0], f[1], f[2], f[4])
        if dom == "*", dow == "*" {
            if hr == "*" {
                if mi == "*" { return "每分钟" }
                if let n = step(mi) { return "每 \(n) 分钟" }
                if let m = Int(mi), (0...59).contains(m) { return "每小时第 \(m) 分" }
            }
            if let n = step(hr), let m = Int(mi) { return m == 0 ? "每 \(n) 小时" : "每 \(n) 小时（第 \(m) 分）" }
        }
        guard let m = Int(mi), (0...59).contains(m) else { return nil }
        let hours = hr.split(separator: ",").compactMap { Int($0) }
        guard !hours.isEmpty, hours.allSatisfy({ (0...23).contains($0) }), hours.count == hr.split(separator: ",").count else { return nil }
        let time = hours.map { String(format: "%02d:%02d", $0, m) }.joined(separator: "、")
        let day: String
        if dom == "*" {
            switch dow {
            case "*": day = "每天"
            case "1-5", "MON-FRI": day = "工作日"
            case "0,6", "6,0", "SAT,SUN": day = "周末"
            default:
                let names = ["日", "一", "二", "三", "四", "五", "六", "日"]
                let ds = dow.split(separator: ",").compactMap { Int($0) }
                guard !ds.isEmpty, ds.count == dow.split(separator: ",").count, ds.allSatisfy({ (0...7).contains($0) }) else { return nil }
                day = "每周" + ds.map { names[$0] }.joined(separator: "、")
            }
        } else if dow == "*", let d = Int(dom), (1...31).contains(d) {
            day = "每月 \(d) 日"
        } else { return nil }
        return "\(day) \(time)"
    }

    public static func interval(minutes mins: Int) -> String {
        if mins % 1440 == 0 { return mins == 1440 ? "每天" : "每 \(mins / 1440) 天" }
        if mins % 60 == 0 { return mins == 60 ? "每小时" : "每 \(mins / 60) 小时" }
        return "每 \(mins) 分钟"
    }

    private static func step(_ field: String) -> Int? {
        guard field.hasPrefix("*/"), let n = Int(field.dropFirst(2)), n > 0 else { return nil }
        return n
    }
}
