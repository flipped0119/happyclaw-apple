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
///
/// Unit tests can use `withScopedHandler` / `withDisabledSink` (backed by `@TaskLocal`) to
/// capture or silence events inside the current task without racing parallel test suites.
public enum HCDiagnosticSink {
    public typealias Handler = @Sendable (HCDiagnosticEvent) -> Void

    private enum ScopedOverride: Sendable {
        case disabled
        case handler(Handler)
    }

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
    @TaskLocal private static var scopedOverride: ScopedOverride?

    public static func setHandler(_ handler: Handler?) {
        box.set(handler)
    }

    public static func withScopedHandler<T>(
        _ handler: @escaping Handler,
        operation: () throws -> T
    ) rethrows -> T {
        try $scopedOverride.withValue(.handler(handler), operation: operation)
    }

    public static func withScopedHandler<T>(
        _ handler: @escaping Handler,
        operation: () async throws -> T
    ) async rethrows -> T {
        try await $scopedOverride.withValue(.handler(handler), operation: operation)
    }

    public static func withDisabledSink<T>(
        operation: () throws -> T
    ) rethrows -> T {
        try $scopedOverride.withValue(.disabled, operation: operation)
    }

    public static func record(
        category: HCDiagnosticEvent.Category,
        level: HCDiagnosticEvent.Level,
        title: String,
        detail: String? = nil,
        durationMs: Int? = nil,
        statusCode: Int? = nil
    ) {
        let activeHandler: Handler?
        switch scopedOverride {
        case .disabled:
            return
        case let .handler(override):
            activeHandler = override
        case nil:
            activeHandler = box.get()
        }
        guard let activeHandler else { return }
        activeHandler(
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
