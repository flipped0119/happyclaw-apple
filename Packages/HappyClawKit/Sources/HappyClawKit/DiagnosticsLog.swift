import Foundation

/// Bounded in-memory + disk-persisted diagnostic ring buffer for REST requests, WebSocket lifecycle,
/// network transitions, and runtime errors (inspired by Scarf `ScarfMonRingBuffer` and Orca `connection-log`).
/// Automatically redacts tokens, cookies, and API keys before storing or exporting.
public struct HCDiagnosticEvent: Identifiable, Sendable, Equatable {
    public enum Category: String, Sendable, Equatable {
        case http
        case websocket
        case network
        case crash
        case app
    }

    public enum Level: String, Sendable, Equatable {
        case info
        case warning
        case error
    }

    public let id: UUID
    public let timestamp: Date
    public let category: Category
    public let level: Level
    public let title: String
    public let detail: String?
    public let durationMs: Int?
    public let statusCode: Int?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: Category,
        level: Level,
        title: String,
        detail: String? = nil,
        durationMs: Int? = nil,
        statusCode: Int? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.title = title
        self.detail = detail
        self.durationMs = durationMs
        self.statusCode = statusCode
    }
}

public final class HCDiagnosticsLog: @unchecked Sendable {
    public static let shared = HCDiagnosticsLog()

    private let lock = NSLock()
    private let capacity: Int
    private let logFileURL: URL?
    private let maxDiskBytes: Int
    private var entries: [HCDiagnosticEvent] = []

    public init(
        capacity: Int = 200,
        logDirectory: URL? = nil,
        maxDiskBytes: Int = 256 * 1024
    ) {
        self.capacity = max(16, capacity)
        self.maxDiskBytes = max(16 * 1024, maxDiskBytes)
        if let logDirectory {
            self.logFileURL = logDirectory.appendingPathComponent("diagnostics.log")
        } else if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = appSupport.appendingPathComponent("HappyClawDiagnostics", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.logFileURL = dir.appendingPathComponent("diagnostics.log")
        } else {
            self.logFileURL = nil
        }
    }

    /// Strips sensitive Bearer tokens, cookies, API keys, and passwords from diagnostic strings.
    public static func redactSecrets(_ raw: String) -> String {
        var text = raw
        let patterns: [(String, String)] = [
            ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=-]{8,}", "$1[REDACTED]"),
            ("(?i)((?:__Host-)?happyclaw_session=)[^;\\s,]+", "$1[REDACTED]"),
            ("(?i)(cookie:\\s*)[^\\r\\n]+", "$1[REDACTED]"),
            ("(?i)(authorization:\\s*)[^\\r\\n]+", "$1[REDACTED]"),
            ("(?i)((?:api[_-]?key|access[_-]?key|session_token|password)[\"']?\\s*[:=]\\s*[\"']?)[^\"'\\s,}]+", "$1[REDACTED]"),
            ("\\bsk-[A-Za-z0-9_-]{12,}\\b", "sk-[REDACTED]"),
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
            }
        }
        return text
    }

    public func record(
        category: HCDiagnosticEvent.Category,
        level: HCDiagnosticEvent.Level,
        title: String,
        detail: String? = nil,
        durationMs: Int? = nil,
        statusCode: Int? = nil
    ) {
        let safeTitle = Self.redactSecrets(title)
        let safeDetail = detail.map(Self.redactSecrets)
        let event = HCDiagnosticEvent(
            category: category,
            level: level,
            title: safeTitle,
            detail: safeDetail,
            durationMs: durationMs,
            statusCode: statusCode
        )
        let formattedLine = Self.formatEventLine(event)
        lock.withLock {
            entries.insert(event, at: 0)
            if entries.count > capacity {
                entries.removeLast(entries.count - capacity)
            }
            appendLineToDiskLocked(formattedLine)
        }
    }

    public func snapshot(limit: Int = 120) -> [HCDiagnosticEvent] {
        lock.withLock {
            Array(entries.prefix(limit))
        }
    }

    public func clear() {
        lock.withLock {
            entries.removeAll()
            if let logFileURL {
                try? FileManager.default.removeItem(at: logFileURL)
            }
        }
    }

    public func persistedLogTail(maxBytes: Int = 64 * 1024) -> String {
        lock.withLock {
            guard let logFileURL,
                  let data = try? Data(contentsOf: logFileURL),
                  !data.isEmpty else {
                return ""
            }
            let slice = data.count > maxBytes ? data.suffix(maxBytes) : data
            return String(data: slice, encoding: .utf8) ?? ""
        }
    }

    public func formattedReport(limit: Int = 120) -> String {
        let live = snapshot(limit: limit).map(Self.formatEventLine).joined(separator: "\n")
        if !live.isEmpty {
            return live
        }
        return persistedLogTail()
    }

    private static func formatEventLine(_ item: HCDiagnosticEvent) -> String {
        let ts = item.timestamp.formatted(.iso8601)
        let code = item.statusCode.map { " HTTP \($0)" } ?? ""
        let ms = item.durationMs.map { " (\($0)ms)" } ?? ""
        let detail = item.detail.map { " — \($0)" } ?? ""
        return "[\(ts)] [\(item.category.rawValue.uppercased())/\(item.level.rawValue.uppercased())] \(item.title)\(code)\(ms)\(detail)"
    }

    private func appendLineToDiskLocked(_ line: String) {
        guard let logFileURL else { return }
        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let lineData = Data((line + "\n").utf8)
        if !fm.fileExists(atPath: logFileURL.path) {
            try? lineData.write(to: logFileURL, options: .atomic)
            return
        }
        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? Int,
           size > maxDiskBytes,
           let existing = try? Data(contentsOf: logFileURL) {
            // Keep newest half when rolling over the bounded disk log.
            let kept = existing.suffix(maxDiskBytes / 2)
            var next = Data(kept)
            next.append(lineData)
            try? next.write(to: logFileURL, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: logFileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: lineData)
        }
    }
}
