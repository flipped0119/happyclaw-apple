import Foundation
import HappyClawKit
#if canImport(MetricKit)
import MetricKit
#endif

/// Stored, redacted client crash summary captured via Apple MetricKit (`MXCrashDiagnostic`)
/// or uncaught Objective-C exceptions, persisted locally for one-tap export, upload, or iCloud sync.
public struct HCCrashReportRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let capturedAt: Date
    public let source: String
    public let appVersion: String
    public let osVersion: String
    public let summary: String
    public let detail: String

    public init(
        id: String = UUID().uuidString,
        capturedAt: Date = Date(),
        source: String,
        appVersion: String,
        osVersion: String,
        summary: String,
        detail: String
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.source = source
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.summary = HCDiagnosticsLog.redactSecrets(summary)
        self.detail = HCDiagnosticsLog.redactSecrets(detail)
    }
}

/// Captures system crash diagnostics (MetricKit on iOS/macOS + uncaught NSException handler),
/// persists up to 10 recent redacted reports locally, and builds exportable diagnostic bundles
/// for ShareSheet, workspace upload, or optional iCloud KVS sync.
public final class HCCrashDiagnosticsCenter: NSObject, @unchecked Sendable {
    public static let shared = HCCrashDiagnosticsCenter()

    private let lock = NSLock()
    private let baseDirectory: URL
    /// Where MetricKit hang / CPU / disk-write diagnostics go (shared with `HCHangWatchdog`).
    public let performanceStore: HCPerformanceReportStore
    private let maxStoredReports = 10
    private var isInstalled = false

    private nonisolated(unsafe) static var activeExceptionFileURL: URL?
    private nonisolated(unsafe) static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?

    public init(baseDirectory: URL? = nil, performanceStore: HCPerformanceReportStore = .shared) {
        self.performanceStore = performanceStore
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            self.baseDirectory = appSupport.appendingPathComponent("HappyClawDiagnostics", isDirectory: true)
        } else {
            self.baseDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("HappyClawDiagnostics", isDirectory: true)
        }
        super.init()
    }

    private var crashesDirectory: URL {
        baseDirectory.appendingPathComponent("crashes", isDirectory: true)
    }

    private var uncaughtExceptionFileURL: URL {
        baseDirectory.appendingPathComponent("last-uncaught-exception.txt")
    }

    /// Registers MetricKit subscriber + uncaught NSException handler once at app launch,
    /// promotes any crash captured during the previous session into structured records, and
    /// starts the main-thread hang watchdog (`HCHangWatchdog`).
    /// `launchedInBackground`: the app was launched into the background (`applicationState ==
    /// .background`); the watchdog then waits for the first active scene.
    public func install(startsHangWatchdog: Bool = true, launchedInBackground: Bool = false) {
        let shouldInstall = lock.withLock { () -> Bool in
            guard !isInstalled else { return false }
            isInstalled = true
            return true
        }
        guard shouldInstall else { return }

        HCDiagnosticsLog.installSharedKitSink()
        try? FileManager.default.createDirectory(at: crashesDirectory, withIntermediateDirectories: true)
        promotePendingUncaughtExceptionIfNeeded()

        #if canImport(MetricKit)
        MXMetricManager.shared.add(self)
        // As Persona's `DevMetrics` does: pick up the diagnostics the system still holds from
        // before this launch (hangs, CPU and disk-write exceptions), deduplicated by content.
        // Reading them decodes every stored payload: off the main thread, not during launch.
        Self.replayInBackground(read: { MXMetricManager.shared.pastDiagnosticPayloads }) { [self] payload in
            recordPerformanceDiagnostics(in: payload)
        }
        #endif
        if startsHangWatchdog, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            HCHangWatchdog.shared.start(paused: launchedInBackground)
        }

        Self.activeExceptionFileURL = uncaughtExceptionFileURL
        Self.previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            let header = "\(exception.name.rawValue): \(exception.reason ?? "No reason")"
            let stack = exception.callStackSymbols.joined(separator: "\n")
            let body = HCDiagnosticsLog.redactSecrets("\(header)\n\n\(stack)")
            if let file = HCCrashDiagnosticsCenter.activeExceptionFileURL {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(body.utf8).write(to: file, options: .atomic)
            }
            HCCrashDiagnosticsCenter.previousExceptionHandler?(exception)
        }
    }

    /// Reads `read()` and hands each item to `record` on a utility queue, never on the caller's
    /// thread (the launch path's main thread); `done` runs there afterwards (tests).
    static func replayInBackground<Item>(
        read: @escaping @Sendable () -> [Item],
        record: @escaping @Sendable (Item) -> Void,
        done: (@Sendable () -> Void)? = nil
    ) {
        DispatchQueue.global(qos: .utility).async {
            for item in read() { record(item) }
            done?()
        }
    }

    private func promotePendingUncaughtExceptionIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: uncaughtExceptionFileURL.path),
              let raw = try? String(contentsOf: uncaughtExceptionFileURL, encoding: .utf8),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let firstLine = raw.components(separatedBy: .newlines).first ?? "Uncaught NSException"
        let record = HCCrashReportRecord(
            source: "NSException",
            appVersion: Self.currentAppVersion(),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            summary: firstLine,
            detail: String(raw.prefix(12_000))
        )
        saveRecord(record)
        HCDiagnosticsLog.shared.record(
            category: .crash,
            level: .error,
            title: "检测到上次运行未捕获异常",
            detail: firstLine
        )
        try? fm.removeItem(at: uncaughtExceptionFileURL)
    }

    public func saveRecord(_ record: HCCrashReportRecord) {
        lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: crashesDirectory, withIntermediateDirectories: true)
            let fileURL = crashesDirectory.appendingPathComponent("crash-\(Int(record.capturedAt.timeIntervalSince1970))-\(record.id.prefix(8)).json")
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(record) {
                try? data.write(to: fileURL, options: .atomic)
            }
            pruneOldReportsLocked()
        }
    }

    public func loadReports() -> [HCCrashReportRecord] {
        lock.withLock {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: crashesDirectory, includingPropertiesForKeys: nil) else {
                return []
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return files
                .filter { $0.pathExtension == "json" }
                .compactMap { url -> HCCrashReportRecord? in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return try? decoder.decode(HCCrashReportRecord.self, from: data)
                }
                .sorted { $0.capturedAt > $1.capturedAt }
        }
    }

    public func clearReports() {
        lock.withLock {
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: crashesDirectory, includingPropertiesForKeys: nil) {
                for url in files {
                    try? fm.removeItem(at: url)
                }
            }
            try? fm.removeItem(at: uncaughtExceptionFileURL)
        }
        if self === Self.shared {
            HCSlowOperationRecorder.shared.reset()
        }
    }

    /// Builds a complete, redacted plain-text diagnostic bundle containing device/app metadata,
    /// recent crash reports, and recent persisted runtime logs.
    public func buildDiagnosticBundleText(
        serverHost: String? = nil,
        extraContext: [String: String] = [:]
    ) -> String {
        let now = Date().formatted(.iso8601)
        var lines: [String] = [
            "=== HappyClaw Apple Client Diagnostic Bundle ===",
            "Generated At: \(now)",
            "App Version: \(Self.currentAppVersion())",
            "OS Version: \(ProcessInfo.processInfo.operatingSystemVersionString)",
        ]
        if let serverHost, !serverHost.isEmpty {
            lines.append("Server Host: \(serverHost)")
        }
        for (k, v) in extraContext.sorted(by: { $0.key < $1.key }) {
            lines.append("\(k): \(HCDiagnosticsLog.redactSecrets(v))")
        }

        let reports = loadReports()
        lines.append("")
        lines.append("=== Crash Reports (\(reports.count)) ===")
        if reports.isEmpty {
            lines.append("(No crash reports recorded on device)")
        } else {
            for r in reports.prefix(5) {
                lines.append("--- [\(r.capturedAt.formatted(.iso8601))] [\(r.source)] \(r.summary) ---")
                lines.append(String(r.detail.prefix(6_000)))
            }
        }

        let stalls = performanceStore.load()
        lines.append("")
        lines.append("=== Main-Thread Hangs & Performance Reports (\(stalls.count)) ===")
        if stalls.isEmpty {
            lines.append("(No hangs recorded on device)")
        } else {
            for report in stalls.prefix(20) { lines.append(report.formatted) }
        }

        let slowOps = HCSlowOperationRecorder.shared.snapshot()
        if !slowOps.isEmpty {
            lines.append("")
            lines.append("=== Slow Operations >= \(HCSlowOperationRecorder.defaultThresholdMs)ms (\(slowOps.count)) ===")
            for sample in slowOps.prefix(20) { lines.append(sample.formatted) }
        }

        lines.append("")
        lines.append("=== Recent Redacted Client Logs ===")
        let liveLogs = HCDiagnosticsLog.shared.formattedReport(limit: 150)
        lines.append(liveLogs.isEmpty ? "(No in-memory logs)" : liveLogs)

        let diskTail = HCDiagnosticsLog.shared.persistedLogTail(maxBytes: 32 * 1024)
        if !diskTail.isEmpty {
            lines.append("")
            lines.append("=== Persisted Disk Log Tail ===")
            lines.append(diskTail)
        }

        return HCDiagnosticsLog.redactSecrets(lines.joined(separator: "\n"))
    }

    /// Writes the diagnostic bundle to a single reusable `.txt` file in the temporary directory
    /// (overwriting any prior export so temp files never accumulate) ready for SwiftUI `ShareLink`.
    public func writeExportBundleFile(
        serverHost: String? = nil,
        extraContext: [String: String] = [:]
    ) throws -> URL {
        let text = buildDiagnosticBundleText(serverHost: serverHost, extraContext: extraContext)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("HappyClaw-Diagnostics-Latest.txt")
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    /// Truncates a string safely at UTF-8 scalar boundaries so its encoded payload never exceeds `maxBytes`.
    public static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let utf8 = text.utf8
        if utf8.count <= maxBytes { return text }
        var end = utf8.startIndex
        var used = 0
        for scalar in text.unicodeScalars {
            let len = scalar.utf8.count
            if used + len > maxBytes { break }
            used += len
            end = text.unicodeScalars.index(after: end)
        }
        return String(text[..<end])
    }

    private func pruneOldReportsLocked() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: crashesDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        let sorted = files
            .filter { $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d1 > d2
            }
        if sorted.count > maxStoredReports {
            for old in sorted.dropFirst(maxStoredReports) {
                try? fm.removeItem(at: old)
            }
        }
    }

    /// Returns `true` when a MetricKit daily metric payload carries zero duration or no actual
    /// metric sections beyond metadata boilerplate (so empty daily deliveries never pollute logs/disk).
    public static func isEmptyMetricPayloadJSON(
        _ data: Data,
        timeStampBegin: Date,
        timeStampEnd: Date
    ) -> Bool {
        guard timeStampEnd.timeIntervalSince(timeStampBegin) > 0, !data.isEmpty else {
            return true
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        let metadataKeys: Set<String> = [
            "timeStampBegin",
            "timeStampEnd",
            "metaData",
            "appVersion",
            "includesMultipleApplicationVersions",
            "latestApplicationVersion",
        ]
        for (key, value) in object where !metadataKeys.contains(key) {
            if value is NSNull { continue }
            if let dict = value as? [String: Any], dict.isEmpty { continue }
            if let array = value as? [Any], array.isEmpty { continue }
            return false
        }
        return true
    }

    /// Returns `true` when a MetricKit diagnostic payload contains no crashes, hangs, CPU, or disk diagnostics.
    public static func isEmptyDiagnosticPayload(
        hasCrashes: Bool,
        hasHangs: Bool,
        hasCPU: Bool,
        hasDiskWrites: Bool
    ) -> Bool {
        !hasCrashes && !hasHangs && !hasCPU && !hasDiskWrites
    }

    /// Ingests a MetricKit daily metric payload JSON, dropping empty payloads before touching logs/disk.
    /// - Returns: `true` when non-empty metrics were recorded; `false` when filtered out as empty.
    @discardableResult
    public func ingestDailyMetricPayloadJSON(
        _ data: Data,
        timeStampBegin: Date,
        timeStampEnd: Date,
        log: HCDiagnosticsLog = .shared
    ) -> Bool {
        guard !Self.isEmptyMetricPayloadJSON(data, timeStampBegin: timeStampBegin, timeStampEnd: timeStampEnd) else {
            return false
        }
        let durationSeconds = max(0, Int(timeStampEnd.timeIntervalSince(timeStampBegin)))
        log.record(
            category: .app,
            level: .info,
            title: "MetricKit 日报指标已接收",
            detail: "window=\(durationSeconds)s bytes=\(data.count)"
        )
        return true
    }

    private static func currentAppVersion() -> String {
        let short = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.4.0"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        return "\(short) (\(build))"
    }
}

#if canImport(MetricKit)
extension HCCrashDiagnosticsCenter: MXMetricManagerSubscriber {
    public func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            _ = ingestDailyMetricPayloadJSON(
                payload.jsonRepresentation(),
                timeStampBegin: payload.timeStampBegin,
                timeStampEnd: payload.timeStampEnd
            )
        }
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let hasCrashes = !(payload.crashDiagnostics ?? []).isEmpty
            let hasHangs = !(payload.hangDiagnostics ?? []).isEmpty
            let hasCPU = !(payload.cpuExceptionDiagnostics ?? []).isEmpty
            let hasDiskWrites = !(payload.diskWriteExceptionDiagnostics ?? []).isEmpty
            guard !Self.isEmptyDiagnosticPayload(
                hasCrashes: hasCrashes,
                hasHangs: hasHangs,
                hasCPU: hasCPU,
                hasDiskWrites: hasDiskWrites
            ) else { continue }

            recordPerformanceDiagnostics(in: payload)
            guard let crashes = payload.crashDiagnostics, !crashes.isEmpty else { continue }
            for crash in crashes {
                let jsonData = crash.jsonRepresentation()
                let jsonText = String(data: jsonData, encoding: .utf8) ?? crash.description
                let sig = crash.signal?.stringValue ?? "-"
                let exc = crash.exceptionType?.stringValue ?? "-"
                let summary = "MetricKit Crash (signal=\(sig), exception=\(exc), reason=\(crash.terminationReason ?? "unknown"))"
                let record = HCCrashReportRecord(
                    source: "MetricKit",
                    appVersion: crash.applicationVersion,
                    osVersion: crash.metaData.osVersion,
                    summary: summary,
                    detail: String(jsonText.prefix(16_000))
                )
                saveRecord(record)
                HCDiagnosticsLog.shared.record(
                    category: .crash,
                    level: .error,
                    title: "MetricKit 收到崩溃诊断报告",
                    detail: summary
                )
            }
        }
    }

    /// Hang, CPU-exception and disk-write-exception diagnostics carry call-stack trees; keep them
    /// next to the watchdog's own hang reports so one export holds every stall.
    private func recordPerformanceDiagnostics(in payload: MXDiagnosticPayload) {
        for hang in payload.hangDiagnostics ?? [] {
            let ms = Int(hang.hangDuration.converted(to: .milliseconds).value)
            let json = hang.jsonRepresentation()
            performanceStore.appendIfNew(HCPerformanceReport(
                id: Self.digestID(json), capturedAt: payload.timeStampEnd, source: .metricKitHang, durationMs: ms, appVersion: hang.applicationVersion,
                osVersion: hang.metaData.osVersion, summary: "MetricKit 卡顿 \(ms)ms",
                detail: Self.jsonText(json, fallback: hang.description)
            ))
        }
        for cpu in payload.cpuExceptionDiagnostics ?? [] {
            let seconds = Int(cpu.totalCPUTime.converted(to: .seconds).value)
            let json = cpu.jsonRepresentation()
            performanceStore.appendIfNew(HCPerformanceReport(
                id: Self.digestID(json), capturedAt: payload.timeStampEnd, source: .metricKitCPU, durationMs: nil, appVersion: cpu.applicationVersion,
                osVersion: cpu.metaData.osVersion, summary: "MetricKit CPU 超限（累计 \(seconds)s）",
                detail: Self.jsonText(json, fallback: cpu.description)
            ))
        }
        for write in payload.diskWriteExceptionDiagnostics ?? [] {
            let mb = Int(write.totalWritesCaused.converted(to: .megabytes).value)
            let json = write.jsonRepresentation()
            performanceStore.appendIfNew(HCPerformanceReport(
                id: Self.digestID(json), capturedAt: payload.timeStampEnd, source: .metricKitDiskWrite, durationMs: nil, appVersion: write.applicationVersion,
                osVersion: write.metaData.osVersion, summary: "MetricKit 磁盘写入超限（\(mb)MB）",
                detail: Self.jsonText(json, fallback: write.description)
            ))
        }
    }

    /// A stable id for one diagnostic (FNV-1a over its JSON, as Persona's `DevMetrics.digest`),
    /// so a payload delivered again is recognized.
    static func digestID(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return "mk-" + String(hash, radix: 16)
    }

    private static func jsonText(_ data: Data, fallback: String) -> String {
        String((String(data: data, encoding: .utf8) ?? fallback).prefix(20_000))
    }
}
#endif
