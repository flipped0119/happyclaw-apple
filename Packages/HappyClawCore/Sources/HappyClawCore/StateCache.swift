import Foundation
import HappyClawKit

/// Serial background disk cache modeled after Persona's `StateCache` (MIT):
/// - Every screen paints immediately from the last known on-disk snapshot on cold start / tab switch (SWR).
/// - Writes are coalesced on a dedicated utility serial queue and skipped when serialized bytes are unchanged.
/// - Cleared completely on sign-out so no account data lingers on disk.
public enum HCStateCache {
    private static let writeQueue = DispatchQueue(label: "io.happyclaw.ios.state-cache", qos: .utility)
    private static let generationLock = NSLock()
    private nonisolated(unsafe) static var clearGenerations: [String: UInt64] = [:]

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private static func resolvedDirectory(_ directory: URL?) -> URL? {
        directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("happyclaw-state", isDirectory: true)
    }

    private static func directoryKey(for dir: URL) -> String {
        dir.standardizedFileURL.path
    }

    private static func currentGeneration(for dir: URL) -> UInt64 {
        let key = directoryKey(for: dir)
        return generationLock.withLock { clearGenerations[key] ?? 0 }
    }

    private static func bumpGeneration(for dir: URL) {
        let key = directoryKey(for: dir)
        generationLock.withLock { clearGenerations[key, default: 0] &+= 1 }
    }

    private static func fileURL(for key: String, suffix: String = ".json", directory: URL? = nil) -> URL? {
        guard let base = resolvedDirectory(directory) else {
            return nil
        }
        let safe = String(key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return base.appendingPathComponent("\(safe)\(suffix)", isDirectory: false)
    }

    public static func load<T: Decodable>(_ key: String, as type: T.Type = T.self, in directory: URL? = nil) -> T? {
        loadFile(key, suffix: ".json", as: type, in: directory)
    }

    public static func loadTail<T: Decodable>(_ key: String, as type: T.Type = T.self, in directory: URL? = nil) -> T? {
        loadFile(key, suffix: ".tail.json", as: type, in: directory)
    }

    private static func loadFile<T: Decodable>(_ key: String, suffix: String, as type: T.Type, in directory: URL?) -> T? {
        guard let url = fileURL(for: key, suffix: suffix, directory: directory) else { return nil }
        return HCPerf.measure(.messageCacheRead) {
            // Read on `writeQueue.sync` so every load observes all prior `saveIfChanged`/`remove` calls (read-after-write consistency).
            let data: Data? = writeQueue.sync {
                try? Data(contentsOf: url)
            }
            guard let data else { return nil }
            return try? JSONDecoder().decode(T.self, from: data)
        }
    }

    public static func flush() {
        writeQueue.sync {}
    }

    /// Reads and decodes a cached snapshot off the caller's actor on the serial cache queue,
    /// preserving read-your-own-writes ordering with `saveIfChanged`, `remove`, and `clearAll`.
    /// Dispatches at `.userInitiated` QoS so GCD priority inheritance boosts any queued `.utility`
    /// write ahead of this read and avoids priority inversion on user-initiated session switches.
    public static func loadAsync<T: Decodable & Sendable>(
        _ key: String,
        as type: T.Type = T.self,
        in directory: URL? = nil
    ) async -> T? {
        await loadFileAsync(for: key, suffix: ".json", as: type, in: directory)
    }

    /// Reads the lightweight `<key>.tail.json` fast-open snapshot off `@MainActor` on the serial cache queue.
    public static func loadTailAsync<T: Decodable & Sendable>(
        _ key: String,
        as type: T.Type = T.self,
        in directory: URL? = nil
    ) async -> T? {
        await loadFileAsync(for: key, suffix: ".tail.json", as: type, in: directory)
    }

    private static func loadFileAsync<T: Decodable & Sendable>(
        for key: String,
        suffix: String,
        as type: T.Type,
        in directory: URL?
    ) async -> T? {
        guard let url = fileURL(for: key, suffix: suffix, directory: directory) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            writeQueue.async(qos: .userInitiated) {
                let decoded: T? = HCPerf.measure(.messageCacheRead) {
                    guard let data = try? Data(contentsOf: url) else {
                        return nil
                    }
                    return try? JSONDecoder().decode(T.self, from: data)
                }
                continuation.resume(returning: decoded)
            }
        }
    }

    public static func saveIfChanged<T: Encodable & Sendable>(_ key: String, value: T, in directory: URL? = nil) {
        saveFileIfChanged(key, suffix: ".json", value: value, in: directory)
    }

    /// Persists a lightweight tail slice to `<key>.tail.json` for fast first-screen hydration.
    public static func saveTailIfChanged<T: Encodable & Sendable>(_ key: String, value: T, in directory: URL? = nil) {
        saveFileIfChanged(key, suffix: ".tail.json", value: value, in: directory)
    }

    private static func saveFileIfChanged<T: Encodable & Sendable>(_ key: String, suffix: String, value: T, in directory: URL?) {
        guard let dir = resolvedDirectory(directory),
              let url = fileURL(for: key, suffix: suffix, directory: dir)
        else {
            return
        }
        let expectedGeneration = currentGeneration(for: dir)
        writeQueue.async {
            guard currentGeneration(for: dir) == expectedGeneration else {
                return
            }
            HCPerf.measure(.messageCacheWrite) {
                guard let data = try? encoder.encode(value) else {
                    return
                }
                guard currentGeneration(for: dir) == expectedGeneration else {
                    return
                }
                writeBytesIfChanged(data, to: url)
            }
        }
    }

    public static func saveSync<T: Encodable>(_ key: String, value: T, in directory: URL? = nil) {
        guard let dir = resolvedDirectory(directory),
              let url = fileURL(for: key, directory: dir)
        else {
            return
        }
        let expectedGeneration = currentGeneration(for: dir)
        HCPerf.measure(.messageCacheWrite) {
            guard let data = try? encoder.encode(value) else {
                return
            }
            writeQueue.sync {
                guard currentGeneration(for: dir) == expectedGeneration else {
                    return
                }
                writeBytesIfChanged(data, to: url)
            }
        }
    }

    public static func remove(_ key: String, in directory: URL? = nil) {
        guard let dir = resolvedDirectory(directory),
              let url = fileURL(for: key, suffix: ".json", directory: dir),
              let tailURL = fileURL(for: key, suffix: ".tail.json", directory: dir)
        else { return }
        let expectedGeneration = currentGeneration(for: dir)
        writeQueue.async {
            guard currentGeneration(for: dir) == expectedGeneration else {
                return
            }
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: tailURL)
        }
    }

    /// Atomically transforms `<key>.json` and re-derives `<key>.tail.json` on `writeQueue`,
    /// preserving read-after-write ordering with `saveIfChanged`, `loadAsync`, `remove`, and `clearAll`.
    /// Removes both files when the transformed array is empty or when an existing full snapshot
    /// cannot be decoded/re-encoded (fail-closed so deleted entries cannot be resurrected).
    public static func updateSnapshots<T: Codable & Sendable>(
        _ key: String,
        as type: [T].Type = [T].self,
        in directory: URL? = nil,
        transform: @escaping @Sendable ([T]) -> [T],
        tailSlice: @escaping @Sendable ([T]) -> [T]
    ) {
        guard let dir = resolvedDirectory(directory),
              let url = fileURL(for: key, suffix: ".json", directory: dir),
              let tailURL = fileURL(for: key, suffix: ".tail.json", directory: dir)
        else { return }
        let expectedGeneration = currentGeneration(for: dir)
        writeQueue.async {
            guard currentGeneration(for: dir) == expectedGeneration else { return }
            let fullExists = FileManager.default.fileExists(atPath: url.path)
            let tailExists = FileManager.default.fileExists(atPath: tailURL.path)
            guard fullExists || tailExists else { return }

            if fullExists {
                guard let data = try? Data(contentsOf: url),
                      let decoded = try? JSONDecoder().decode([T].self, from: data)
                else {
                    try? FileManager.default.removeItem(at: url)
                    try? FileManager.default.removeItem(at: tailURL)
                    return
                }
                let updated = transform(decoded)
                guard !updated.isEmpty else {
                    try? FileManager.default.removeItem(at: url)
                    try? FileManager.default.removeItem(at: tailURL)
                    return
                }
                let tail = tailSlice(updated)
                guard let updatedData = try? encoder.encode(updated),
                      let tailData = try? encoder.encode(tail)
                else {
                    try? FileManager.default.removeItem(at: url)
                    try? FileManager.default.removeItem(at: tailURL)
                    return
                }
                guard currentGeneration(for: dir) == expectedGeneration else { return }
                writeBytesIfChanged(updatedData, to: url)
                if tail.isEmpty {
                    try? FileManager.default.removeItem(at: tailURL)
                } else {
                    writeBytesIfChanged(tailData, to: tailURL)
                }
            } else if tailExists {
                guard let data = try? Data(contentsOf: tailURL),
                      let decoded = try? JSONDecoder().decode([T].self, from: data)
                else {
                    try? FileManager.default.removeItem(at: tailURL)
                    return
                }
                let updatedTail = transform(decoded)
                guard !updatedTail.isEmpty,
                      let tailData = try? encoder.encode(updatedTail)
                else {
                    try? FileManager.default.removeItem(at: tailURL)
                    return
                }
                guard currentGeneration(for: dir) == expectedGeneration else { return }
                writeBytesIfChanged(tailData, to: tailURL)
            }
        }
    }

    /// Removes cached `.json` files whose filename starts with `prefix` (e.g. legacy pre-SHA256
    /// `"messages_"` entries left behind by older builds) without touching newer `"session_messages_"` files.
    public static func removeFiles(withPrefix prefix: String, in directory: URL? = nil) {
        guard !prefix.isEmpty, let dir = resolvedDirectory(directory) else { return }
        let expectedGeneration = currentGeneration(for: dir)
        writeQueue.async {
            guard currentGeneration(for: dir) == expectedGeneration else {
                return
            }
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { return }
            for url in items where url.pathExtension == "json" && url.lastPathComponent.hasPrefix(prefix) {
                guard currentGeneration(for: dir) == expectedGeneration else {
                    return
                }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    public static func clearAll(in directory: URL? = nil) {
        guard let dir = resolvedDirectory(directory) else { return }
        // Advance generation synchronously before draining `writeQueue` so any enqueued
        // `saveIfChanged` or `remove` block from before sign-out is dropped instead of racing.
        bumpGeneration(for: dir)
        writeQueue.sync {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private static func writeBytesIfChanged(_ data: Data, to url: URL) {
        if let existing = try? Data(contentsOf: url), existing == data {
            return
        }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(iOS)
        let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let writeOptions: Data.WritingOptions = [.atomic]
        #endif
        try? data.write(to: url, options: writeOptions)
    }
}

/// Explicit outcome returned by coalesced domain refreshes so callers advance widget / snapshot
/// freshness ONLY on real server fetches (`.fetchedFresh` / `.coalescedFresh`), never on cache
/// reuse, partial failures, failures, or cancellations (RFC-0002 §4.1).
public enum HCRefreshOutcome: String, Equatable, Sendable, Codable {
    case fetchedFresh
    case coalescedFresh
    case reusedCache
    case partialFailure
    case failed
    case cancelled

    public var isFreshSuccess: Bool {
        self == .fetchedFresh || self == .coalescedFresh
    }
}

/// Coalesces overlapping refreshes per logical domain key (adapted from Persona's `CoalescedRefresh`, MIT)
/// with optional stale-while-revalidate TTL so switching tabs never storms the server.
@MainActor
public final class HCCoalescedRefresh {
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var inFlightOutcomes: [String: Task<HCRefreshOutcome, Never>] = [:]
    private var generation = UUID()
    private var lastSucceededAt: [String: Date] = [:]

    public init() {}

    public func isFresh(_ key: String, ttl: TimeInterval, now: Date = Date()) -> Bool {
        guard let last = lastSucceededAt[key] else { return false }
        let elapsed = now.timeIntervalSinceReferenceDate - last.timeIntervalSinceReferenceDate
        return elapsed >= 0 && elapsed < ttl
    }

    /// 合并同键刷新并跳过有效 TTL。写入成功后可用 `afterCurrent` 等待旧请求，再取最新结果，
    /// 而不是把写入前已启动的读取当作写入后的刷新。
    public func run(
        key: String,
        ttl: TimeInterval = 30,
        force: Bool = false,
        afterCurrent: Bool = false,
        operation: @escaping @MainActor () async -> Bool
    ) async {
        if !force && !afterCurrent && isFresh(key, ttl: ttl) {
            return
        }
        let generation = self.generation
        if let existing = inFlight[key] {
            await existing.value
            guard afterCurrent, self.generation == generation, !Task.isCancelled else { return }
            if let next = inFlight[key] {
                await next.value
                return
            }
        }

        let task = Task { @MainActor in
            defer { if self.generation == generation { self.inFlight.removeValue(forKey: key) } }
            let succeeded = await operation()
            guard self.generation == generation, !Task.isCancelled else { return }
            if succeeded {
                self.lastSucceededAt[key] = Date()
            }
        }
        inFlight[key] = task
        await task.value
    }

    /// Coalesced refresh variant that propagates the real `HCRefreshOutcome` to both the initiating
    /// caller and all coalesced waiters (waiters observing a fresh fetch receive `.coalescedFresh`;
    /// `.partialFailure`, `.failed`, `.cancelled`, and `.reusedCache` are surfaced faithfully).
    public func runWithOutcome(
        key: String,
        ttl: TimeInterval = 30,
        force: Bool = false,
        afterCurrent: Bool = false,
        now: Date = Date(),
        operation: @escaping @MainActor () async -> HCRefreshOutcome
    ) async -> HCRefreshOutcome {
        if !force && !afterCurrent && isFresh(key, ttl: ttl, now: now) {
            return .reusedCache
        }
        let generation = self.generation
        if let existing = inFlightOutcomes[key] {
            let outcome = await existing.value
            if !afterCurrent {
                guard !Task.isCancelled else { return .cancelled }
                return outcome == .fetchedFresh ? .coalescedFresh : outcome
            }
            guard self.generation == generation, !Task.isCancelled else {
                return .cancelled
            }
            if let next = inFlightOutcomes[key] {
                let nextOutcome = await next.value
                guard !Task.isCancelled else { return .cancelled }
                return nextOutcome == .fetchedFresh ? .coalescedFresh : nextOutcome
            }
        }

        let task = Task<HCRefreshOutcome, Never> { @MainActor in
            defer {
                if self.generation == generation {
                    self.inFlightOutcomes.removeValue(forKey: key)
                }
            }
            let outcome = await operation()
            guard self.generation == generation, !Task.isCancelled else {
                return .cancelled
            }
            if outcome == .fetchedFresh {
                self.lastSucceededAt[key] = now
            }
            return outcome
        }
        inFlightOutcomes[key] = task
        let result = await task.value
        guard !Task.isCancelled else { return .cancelled }
        return result
    }

    public func invalidate(_ key: String) {
        lastSucceededAt.removeValue(forKey: key)
    }

    public func resetAll() {
        generation = UUID()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        for task in inFlightOutcomes.values {
            task.cancel()
        }
        inFlightOutcomes.removeAll()
        lastSucceededAt.removeAll()
    }
}
