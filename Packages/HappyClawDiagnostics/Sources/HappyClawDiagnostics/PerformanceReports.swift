import Foundation
import HappyClawKit

/// One recorded main-thread stall: from the hang watchdog, or a MetricKit hang / CPU / disk-write
/// diagnostic. Stored on device only and redacted like the crash reports.
public struct HCPerformanceReport: Identifiable, Codable, Sendable, Equatable {
    public enum Source: String, Codable, Sendable {
        case watchdog
        case metricKitHang = "metrickit.hang"
        case metricKitCPU = "metrickit.cpu"
        case metricKitDiskWrite = "metrickit.disk_write"
        case unknown

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Source(rawValue: raw) ?? .unknown
        }
    }

    public let id: String
    public let capturedAt: Date
    public let source: Source
    /// Main thread blocked this long (watchdog, MetricKit hang); `nil` for CPU / disk reports.
    public let durationMs: Int?
    public let appVersion: String
    public let osVersion: String
    public let summary: String
    /// Intervals open on the main thread when the stall crossed the threshold (watchdog only).
    public let openIntervals: [HCPerfMainThreadSnapshot.OpenInterval]?
    public let breadcrumbs: [String]?
    /// The main thread's frames when the hang crossed the threshold, innermost first (watchdog only):
    /// `binary +0xoffset symbol <uuid>`, symbolicated with the build's dSYM where the symbol is stripped.
    public let mainThreadStack: [String]?
    /// MetricKit call-stack tree JSON (truncated), or the watchdog's own detail.
    public let detail: String

    public init(
        id: String = UUID().uuidString,
        capturedAt: Date = Date(),
        source: Source,
        durationMs: Int?,
        appVersion: String,
        osVersion: String,
        summary: String,
        openIntervals: [HCPerfMainThreadSnapshot.OpenInterval]? = nil,
        breadcrumbs: [String]? = nil,
        mainThreadStack: [String]? = nil,
        detail: String = ""
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.source = source
        self.durationMs = durationMs
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.summary = HCDiagnosticsLog.redactSecrets(summary)
        self.openIntervals = openIntervals
        self.breadcrumbs = breadcrumbs?.map(HCDiagnosticsLog.redactSecrets)
        self.mainThreadStack = mainThreadStack.map { Array($0.prefix(64)) }
        self.detail = HCDiagnosticsLog.redactSecrets(String(detail.prefix(24_000)))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        capturedAt = (try? c.decode(Date.self, forKey: .capturedAt)) ?? .distantPast
        source = (try? c.decode(Source.self, forKey: .source)) ?? .unknown
        durationMs = try? c.decodeIfPresent(Int.self, forKey: .durationMs)
        appVersion = (try? c.decode(String.self, forKey: .appVersion)) ?? ""
        osVersion = (try? c.decode(String.self, forKey: .osVersion)) ?? ""
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        openIntervals = try? c.decodeIfPresent([HCPerfMainThreadSnapshot.OpenInterval].self, forKey: .openIntervals)
        breadcrumbs = try? c.decodeIfPresent([String].self, forKey: .breadcrumbs)
        mainThreadStack = try? c.decodeIfPresent([String].self, forKey: .mainThreadStack)
        detail = (try? c.decode(String.self, forKey: .detail)) ?? ""
    }

    /// One plain-text block for the export bundle and the copy action.
    public var formatted: String {
        var lines = ["[\(capturedAt.formatted(.iso8601))] [\(source.rawValue)] \(summary)"]
        if let openIntervals, !openIntervals.isEmpty {
            lines.append("  主线程进行中：" + openIntervals.map { "\($0.lane)(\($0.openForMs)ms)" }.joined(separator: " > "))
        }
        if let breadcrumbs, !breadcrumbs.isEmpty {
            lines.append("  最近事件：" + breadcrumbs.suffix(16).joined(separator: " | "))
        }
        if let mainThreadStack, !mainThreadStack.isEmpty {
            lines.append("  主线程调用栈：")
            lines.append(contentsOf: mainThreadStack.enumerated().map { "    \($0.offset) \($0.element)" })
        }
        if !detail.isEmpty { lines.append(String(detail.prefix(4_000))) }
        return lines.joined(separator: "\n")
    }
}

/// Keeps the most recent performance reports in one JSON file. Writes happen on a private serial
/// queue; reads are synchronous and meant for background work (`OffMainWork`) or tests.
public final class HCPerformanceReportStore: @unchecked Sendable {
    public static let shared = HCPerformanceReportStore()

    private let queue = DispatchQueue(label: "io.happyclaw.diagnostics.performance", qos: .utility)
    private let fileURL: URL?
    private let capacity: Int
    private let lock = NSLock()
    private var cache: [HCPerformanceReport]?

    public init(directory: URL? = nil, capacity: Int = 40) {
        self.capacity = max(1, capacity)
        if let directory {
            fileURL = directory.appendingPathComponent("performance-reports.json")
        } else if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil {
            fileURL = nil
        } else if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            fileURL = appSupport.appendingPathComponent("HappyClawDiagnostics", isDirectory: true)
                .appendingPathComponent("performance-reports.json")
        } else {
            fileURL = nil
        }
    }

    public func append(_ report: HCPerformanceReport) {
        lock.withLock {
            var current = loadLocked()
            current.insert(report, at: 0)
            if current.count > capacity { current.removeLast(current.count - capacity) }
            cache = current
        }
        scheduleWrite()
    }

    /// Newest first.
    public func load() -> [HCPerformanceReport] {
        lock.withLock { loadLocked() }
    }

    public func clear() {
        lock.withLock { cache = [] }
        scheduleWrite()
    }

    /// Waits for pending writes (tests, export).
    public func flush() { queue.sync {} }

    /// Adds `report` unless one with the same id is already kept (MetricKit hands the same
    /// payload again through `pastDiagnosticPayloads`). Returns whether it was added.
    @discardableResult
    public func appendIfNew(_ report: HCPerformanceReport) -> Bool {
        let added = lock.withLock { () -> Bool in
            var current = loadLocked()
            guard !current.contains(where: { $0.id == report.id }) else { return false }
            current.insert(report, at: 0)
            if current.count > capacity { current.removeLast(current.count - capacity) }
            cache = current
            return true
        }
        if added { scheduleWrite() }
        return added
    }

    /// The plain-text hang report the diagnostics screen shares: a header, then every kept
    /// report, newest first. Nothing leaves the device unless the user shares the file.
    public func exportText(header: [String] = []) -> String {
        let reports = load()
        var lines = header
        lines.append("=== 主线程卡顿与性能报告（\(reports.count) 条，新的在前）===")
        if reports.isEmpty { lines.append("（本机未记录卡顿）") }
        for report in reports {
            lines.append("")
            lines.append(report.formatted)
        }
        return lines.joined(separator: "\n")
    }

    /// Writes `exportText` to a temporary file for the share sheet.
    public func writeExportFile(header: [String] = []) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HappyClaw-Hangs-Latest.txt")
        try Data(exportText(header: header).utf8).write(to: url, options: .atomic)
        return url
    }

    private func loadLocked() -> [HCPerformanceReport] {
        if let cache { return cache }
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else {
            cache = []
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([HCPerformanceReport].self, from: data)) ?? []
        cache = decoded
        return decoded
    }

    private func scheduleWrite() {
        guard let fileURL else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let snapshot = self.lock.withLock { self.cache ?? [] }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
