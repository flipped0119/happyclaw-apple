import Foundation
import SwiftUI
#if canImport(UIKit) && canImport(SafariServices)
import SafariServices
#endif

// Link handling after nwverse/persona (MIT): a tap on a web link opens it in the app
// (Safari view controller), the message's long-press menu offers Open / Open in Safari /
// Copy Link, and only safe schemes leave the app. Behaviour only; no code was copied.

/// What a tapped link may do.
enum HCLinkPolicy {
    enum Action: Equatable { case inApp(URL), system(URL), refuse }

    /// http(s) opens in the app; mailto/tel/sms go to the system; everything else
    /// (javascript:, file:, data:, custom app schemes from model output) is refused.
    static func action(for url: URL) -> Action {
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false ? .inApp(url) : .refuse
        case "mailto", "tel", "sms": return .system(url)
        default: return .refuse
        }
    }

    /// The message's web links in order, de-duplicated, at most `limit` (for the long-press menu).
    static func webLinks(in text: String, limit: Int = 3) -> [URL] {
        guard text.contains("http") || text.contains("www."),
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var seen = Set<String>(), out: [URL] = []
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  seen.insert(url.absoluteString).inserted else { continue }
            out.append(url)
            if out.count == limit { break }
        }
        return out
    }

    /// `host/path…` short enough for a menu title.
    static func shortTitle(_ url: URL) -> String {
        let host = (url.host ?? "").replacingOccurrences(of: "www.", with: "")
        let path = url.path == "/" ? "" : url.path
        let full = host + path
        return full.count > 36 ? String(full.prefix(35)) + "…" : full
    }
}

/// A web page the chat asked to show in the app.
struct HCWebPage: Identifiable, Equatable {
    let url: URL
    var id: String { url.absoluteString }
}

#if canImport(UIKit) && canImport(SafariServices)
struct HCSafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        return SFSafariViewController(url: url, configuration: config)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif
