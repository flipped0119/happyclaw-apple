import Foundation

/// Bounded in-memory diagnostic ring buffer for REST requests, WebSocket lifecycle,
/// and network transitions (inspired by Scarf `ScarfMonRingBuffer` and Orca `connection-log`).
/// Never stores credentials, cookies, tokens, or message bodies.
public struct HCDiagnosticEvent: Identifiable, Sendable, Equatable {
    public enum Category: String, Sendable, Equatable {
        case http
        case websocket
        case network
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
    private var entries: [HCDiagnosticEvent] = []

    public init(capacity: Int = 120) {
        self.capacity = max(16, capacity)
    }

    public func record(
        category: HCDiagnosticEvent.Category,
        level: HCDiagnosticEvent.Level,
        title: String,
        detail: String? = nil,
        durationMs: Int? = nil,
        statusCode: Int? = nil
    ) {
        let event = HCDiagnosticEvent(
            category: category,
            level: level,
            title: title,
            detail: detail,
            durationMs: durationMs,
            statusCode: statusCode
        )
        lock.withLock {
            entries.insert(event, at: 0)
            if entries.count > capacity {
                entries.removeLast(entries.count - capacity)
            }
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
        }
    }

    public func formattedReport(limit: Int = 60) -> String {
        let formatter = ISO8601DateFormatter()
        return snapshot(limit: limit).map { item in
            let ts = formatter.string(from: item.timestamp)
            let code = item.statusCode.map { " HTTP \($0)" } ?? ""
            let ms = item.durationMs.map { " (\($0)ms)" } ?? ""
            let detail = item.detail.map { " — \($0)" } ?? ""
            return "[\(ts)] [\(item.category.rawValue.uppercased())/\(item.level.rawValue.uppercased())] \(item.title)\(code)\(ms)\(detail)"
        }.joined(separator: "\n")
    }
}
