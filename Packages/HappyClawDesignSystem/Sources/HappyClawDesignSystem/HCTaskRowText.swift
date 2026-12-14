import Foundation

enum HCTaskRowText {
    /// A subtitle that only restates the (truncated) title, e.g. the command repeated.
    static func repeats(title: String, subtitle: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "…", with: "")
        let head = String(t.prefix(24))
        return !head.isEmpty && subtitle.hasPrefix(head)
    }
}
