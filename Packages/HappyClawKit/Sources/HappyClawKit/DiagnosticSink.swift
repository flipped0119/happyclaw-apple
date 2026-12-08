import Foundation

/// Lightweight diagnostic event emitted by `HappyClawKit` (HTTP requests, network transitions,
/// transport errors). Persistence, redaction, MetricKit crash capture, and export live in
/// `HappyClawDiagnostics`, which subscribes via `HCDiagnosticSink.setHandler(_:)`.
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

/// Process-wide zero-overhead forwarding hook from `HappyClawKit` to `HappyClawDiagnostics`.
/// Extensions (Widgets, Share Extension) that link `HappyClawKit` without `HappyClawDiagnostics`
/// leave the handler unset so recording is a fast no-op.
public enum HCDiagnosticSink {
    public typealias Handler = @Sendable (HCDiagnosticEvent) -> Void

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: Handler?

        func get() -> Handler? {
            lock.withLock { handler }
        }

        func set(_ newHandler: Handler?) {
            lock.withLock { handler = newHandler }
        }
    }

    private static let box = Box()

    public static func setHandler(_ handler: Handler?) {
        box.set(handler)
    }

    public static func record(
        category: HCDiagnosticEvent.Category,
        level: HCDiagnosticEvent.Level,
        title: String,
        detail: String? = nil,
        durationMs: Int? = nil,
        statusCode: Int? = nil
    ) {
        guard let handler = box.get() else { return }
        handler(
            HCDiagnosticEvent(
                category: category,
                level: level,
                title: title,
                detail: detail,
                durationMs: durationMs,
                statusCode: statusCode
            )
        )
    }
}
