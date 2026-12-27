import Foundation
import SwiftUI
#if canImport(UIKit) && canImport(SafariServices)
import SafariServices
#endif

// Link handling after nwverse/persona (MIT): a tap on a web link opens it in the app
// (Safari view controller), the message's long-press menu offers Open / Open in Safari /
// Copy Link, and only safe schemes leave the app. Behaviour only; no code was copied.

/// What a tapped link may do.
public enum HCLinkPolicy {
    public enum Action: Equatable { case inApp(URL), system(URL), refuse }

    /// http(s) opens in the app; mailto/tel/sms go to the system; everything else
    /// (javascript:, file:, data:, custom app schemes from model output) is refused.
    public static func action(for url: URL) -> Action {
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false ? .inApp(url) : .refuse
        case "mailto", "tel", "sms": return .system(url)
        default: return .refuse
        }
    }

    /// The message's explicit web links in order, de-duplicated, at most `limit` (for the long-press menu).
    /// Reuses `ChatPlainLinkDetector` so filenames like `README.md` or `deploy.sh` are never listed.
    public static func webLinks(in text: String, limit: Int = 3) -> [URL] {
        var seen = Set<String>(), out: [URL] = []
        for match in ChatPlainLinkDetector.matches(in: text) {
            let url = match.url
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  seen.insert(url.absoluteString).inserted else { continue }
            out.append(url)
            if out.count == limit { break }
        }
        return out
    }

    /// `host/path` short enough for a menu title, middle-truncating long paths so sibling URLs
    /// under the same repository or domain keep their distinguishing trailing segments.
    public static func shortTitle(_ url: URL) -> String {
        let rawHost = url.host ?? ""
        let host = rawHost.lowercased().hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let path = url.path == "/" ? "" : url.path
        let full = host + path
        guard full.count > 36 else { return full }
        let segments = path.split(separator: "/").map(String.init)
        if !host.isEmpty {
            if segments.count >= 3 {
                let tail2 = segments.suffix(2).joined(separator: "/")
                let withTail2 = "\(host)/…/\(tail2)"
                if withTail2.count <= 38 { return withTail2 }
            }
            if segments.count >= 2, let tail1 = segments.last {
                let withTail1 = "\(host)/…/\(tail1)"
                if withTail1.count <= 38 { return withTail1 }
            }
        }
        // Fallback: keep host/head + tail so long single-segment or host-only URLs stay distinguishable.
        let headCount = min(18, max(host.count, 12))
        let tailCount = max(8, 35 - headCount)
        return String(full.prefix(headCount)) + "…" + String(full.suffix(tailCount))
    }
}

/// Bounded cache of per-message menu metadata (extracted web links and workspace file references).
///
/// SwiftUI eagerly evaluates `Menu { ... }` / `.contextMenu { ... }` builders during row body
/// evaluation; caching avoids re-running `NSDataDetector`, file-path regexes, and Markdown image
/// scans when scrolling, recycling cells, or rendering split parts of one long reply.
public final class ChatMessageMenuMetadataCache: @unchecked Sendable {
    public struct Entry: Equatable, Sendable {
        public let webLinks: [URL]
        public let fileRefs: [String]

        public init(webLinks: [URL], fileRefs: [String]) {
            self.webLinks = webLinks
            self.fileRefs = fileRefs
        }
    }

    private final class Box: NSObject, Sendable {
        let content: String
        let entry: Entry
        init(content: String, entry: Entry) {
            self.content = content
            self.entry = entry
        }
    }

    public static let shared = ChatMessageMenuMetadataCache()
    private let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 512
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()

    /// Compact FNV-1a 64-bit hash key so even >64 KB split replies (10–30 parts sharing one
    /// `message.content`) stay cached without retaining duplicate NSString keys or re-running
    /// `NSDataDetector` on every part row.
    private static func cacheKey(for content: String) -> NSString {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in content.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "\(content.utf8.count):\(hash)" as NSString
    }

    public func metadata(for content: String, fileRefsBuilder: (String) -> [String]) -> Entry {
        let key = Self.cacheKey(for: content)
        if let hit = cache.object(forKey: key), hit.content == content {
            return hit.entry
        }
        let entry = Entry(webLinks: HCLinkPolicy.webLinks(in: content), fileRefs: fileRefsBuilder(content))
        let cost = max(64, entry.webLinks.count * 128 + entry.fileRefs.count * 64 + min(content.utf8.count, 16_384))
        cache.setObject(Box(content: content, entry: entry), forKey: key, cost: cost)
        return entry
    }

    public func removeAll() {
        cache.removeAllObjects()
    }
}

/// A web page the chat asked to show in the app.
public struct HCWebPage: Identifiable, Equatable {
    public let url: URL
    public var id: String { url.absoluteString }

    public init(url: URL) {
        self.url = url
    }
}

#if canImport(UIKit) && canImport(SafariServices)
public struct HCSafariView: UIViewControllerRepresentable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }
    public func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        return SFSafariViewController(url: url, configuration: config)
    }
    public func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif
