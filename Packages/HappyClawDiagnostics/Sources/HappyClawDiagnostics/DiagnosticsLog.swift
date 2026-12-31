import Foundation
import HappyClawKit

/// Bounded in-memory + disk-persisted diagnostic ring buffer for REST requests, WebSocket lifecycle,
/// network transitions, and runtime errors (inspired by Scarf `ScarfMonRingBuffer` and Orca `connection-log`).
/// Automatically redacts tokens, cookies, and API keys before storing or exporting.
public final class HCDiagnosticsLog: @unchecked Sendable {
    public static let shared = HCDiagnosticsLog()

    /// Routes `HappyClawKit`'s process-wide `HCDiagnosticSink` into `HCDiagnosticsLog.shared`
    /// (redacting secrets). Kept static and bound to `shared` so ephemeral instances cannot
    /// hijack or drop global diagnostics upon deallocation.
    public static func installSharedKitSink() {
        HCDiagnosticSink.setHandler { event in
            HCDiagnosticsLog.shared.record(event)
        }
        HCSlowOperationSink.setHandler { operation, durationMs, detail in
            if HCSlowOperationRecorder.shared.record(operation: operation, durationMs: durationMs, detail: detail) {
                HCDiagnosticsLog.shared.record(
                    category: .app,
                    level: .warning,
                    title: "Slow operation: \(operation)",
                    detail: detail,
                    durationMs: durationMs
                )
            }
        }
    }

    /// Task-scoped bridge for tests: routes `HappyClawKit` events recorded inside `operation`
    /// into this log instance without touching process-wide state.
    public func withKitSink<T>(_ operation: () throws -> T) rethrows -> T {
        try HCDiagnosticSink.withScopedHandler({ self.record($0) }, operation: operation)
    }

    public func withKitSink<T>(_ operation: () async throws -> T) async rethrows -> T {
        try await HCDiagnosticSink.withScopedHandler({ self.record($0) }, operation: operation)
    }

    private let lock = NSLock()
    private let diskQueue = DispatchQueue(label: "io.happyclaw.diagnostics.disk", qos: .utility)
    private let capacity: Int
    private let logFileURL: URL?
    private let maxDiskBytes: Int
    private var entries: [HCDiagnosticEvent] = []
    private var pendingDiskLines: [String] = []
    private var diskFlushScheduled = false

    public init(
        capacity: Int = 200,
        logDirectory: URL? = nil,
        maxDiskBytes: Int = 256 * 1024
    ) {
        self.capacity = max(16, capacity)
        self.maxDiskBytes = max(16 * 1024, maxDiskBytes)
        if let logDirectory {
            self.logFileURL = logDirectory.appendingPathComponent("diagnostics.log")
        } else if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil {
            // Keep unit test runs isolated from the host's real Application Support directory.
            self.logFileURL = nil
        } else if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = appSupport.appendingPathComponent("HappyClawDiagnostics", isDirectory: true)
            self.logFileURL = dir.appendingPathComponent("diagnostics.log")
        } else {
            self.logFileURL = nil
        }
    }

    /// Strips common Bearer tokens, JWTs, cookies, API keys, query tokens, and passwords from diagnostic strings
    /// using best-effort pattern matching.
    public static func redactSecrets(_ raw: String) -> String {
        var text = raw
        let patterns: [(String, String)] = [
            ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=-]{8,}", "$1[REDACTED]"),
            ("(?i)((?:__Host-)?happyclaw_session=)[^;\\s,&]+", "$1[REDACTED]"),
            ("(?i)(cookie:\\s*)[^\\r\\n]+", "$1[REDACTED]"),
            ("(?i)(authorization:\\s*)[^\\r\\n]+", "$1[REDACTED]"),
            ("(?i)((?:api[_-]?key|access[_-]?key|access[_-]?token|refresh[_-]?token|session[_-]?token|token|secret|password)[\"']?\\s*[:=]\\s*[\"']?)[^\"'\\s,&}]+", "$1[REDACTED]"),
            ("\\bsk-[A-Za-z0-9_-]{12,}\\b", "sk-[REDACTED]"),
            ("\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{8,}\\b", "[JWT_REDACTED]"),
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
        record(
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

    public func record(_ rawEvent: HCDiagnosticEvent) {
        let safeTitle = Self.redactSecrets(rawEvent.title)
        let safeDetail = rawEvent.detail.map(Self.redactSecrets)
        let event = HCDiagnosticEvent(
            id: rawEvent.id,
            timestamp: rawEvent.timestamp,
            category: rawEvent.category,
            level: rawEvent.level,
            title: safeTitle,
            detail: safeDetail,
            durationMs: rawEvent.durationMs,
            statusCode: rawEvent.statusCode
        )
        let formattedLine = Self.formatEventLine(event)
        var shouldScheduleFlush = false
        lock.withLock {
            entries.insert(event, at: 0)
            if entries.count > capacity {
                entries.removeLast(entries.count - capacity)
            }
            if logFileURL != nil {
                pendingDiskLines.append(formattedLine)
                if !diskFlushScheduled {
                    diskFlushScheduled = true
                    shouldScheduleFlush = true
                }
            }
        }
        if shouldScheduleFlush {
            diskQueue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                self?.flushPendingLinesOnDiskQueue()
            }
        }
    }

    /// Synchronously drains queued disk writes onto the background I/O queue (call before reading/exporting logs).
    public func flushPendingDiskWrites() {
        diskQueue.sync {
            flushPendingLinesOnDiskQueue()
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
            pendingDiskLines.removeAll()
            diskFlushScheduled = false
        }
        if self === Self.shared {
            HCSlowOperationRecorder.shared.reset()
        }
        let targetURL = logFileURL
        diskQueue.async {
            if let targetURL {
                try? FileManager.default.removeItem(at: targetURL)
            }
        }
    }

    public func persistedLogTail(maxBytes: Int = 64 * 1024) -> String {
        guard let logFileURL else { return "" }
        return diskQueue.sync {
            flushPendingLinesOnDiskQueue()
            guard let data = try? Data(contentsOf: logFileURL), !data.isEmpty else {
                return ""
            }
            let slice = data.count > maxBytes ? data.suffix(maxBytes) : data
            return String(decoding: slice, as: UTF8.self)
        }
    }

    /// Returns formatted in-memory events only (call `persistedLogTail` separately for on-disk history).
    public func formattedReport(limit: Int = 120) -> String {
        snapshot(limit: limit).map(Self.formatEventLine).joined(separator: "\n")
    }

    private static func formatEventLine(_ item: HCDiagnosticEvent) -> String {
        let ts = item.timestamp.formatted(.iso8601)
        let code = item.statusCode.map { " HTTP \($0)" } ?? ""
        let ms = item.durationMs.map { " (\($0)ms)" } ?? ""
        let detail = item.detail.map { " — \($0)" } ?? ""
        return "[\(ts)] [\(item.category.rawValue.uppercased())/\(item.level.rawValue.uppercased())] \(item.title)\(code)\(ms)\(detail)"
    }

    private func flushPendingLinesOnDiskQueue() {
        let lines: [String] = lock.withLock {
            diskFlushScheduled = false
            guard !pendingDiskLines.isEmpty else { return [] }
            let batch = pendingDiskLines
            pendingDiskLines.removeAll(keepingCapacity: true)
            return batch
        }
        guard !lines.isEmpty, let logFileURL else { return }
        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let batchData = Data((lines.joined(separator: "\n") + "\n").utf8)
        if !fm.fileExists(atPath: logFileURL.path) {
            try? batchData.write(to: logFileURL, options: .atomic)
            return
        }
        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? Int,
           size + batchData.count > maxDiskBytes,
           let existing = try? Data(contentsOf: logFileURL) {
            let kept = existing.suffix(maxDiskBytes / 2)
            var next = Data(kept)
            next.append(batchData)
            try? next.write(to: logFileURL, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: logFileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: batchData)
        }
    }
}
