import Foundation

/// Serial background disk cache modeled after Persona's `StateCache` (MIT):
/// - Every screen paints immediately from the last known on-disk snapshot on cold start / tab switch (SWR).
/// - Writes are coalesced on a dedicated utility serial queue and skipped when serialized bytes are unchanged.
/// - Cleared completely on sign-out so no account data lingers on disk.
public enum HCStateCache {
    private static let writeQueue = DispatchQueue(label: "io.happyclaw.ios.state-cache", qos: .utility)

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private static func fileURL(for key: String, directory: URL? = nil) -> URL? {
        guard let base = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("happyclaw-state", isDirectory: true)
        else {
            return nil
        }
        let safe = String(key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return base.appendingPathComponent("\(safe).json", isDirectory: false)
    }

    public static func load<T: Decodable>(_ key: String, as type: T.Type = T.self, in directory: URL? = nil) -> T? {
        guard let url = fileURL(for: key, directory: directory) else { return nil }
        // Read on `writeQueue.sync` so every load observes all prior `saveIfChanged`/`remove` calls (read-after-write consistency).
        let data: Data? = writeQueue.sync {
            try? Data(contentsOf: url)
        }
        guard let data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public static func flush() {
        writeQueue.sync {}
    }

    public static func saveIfChanged<T: Encodable & Sendable>(_ key: String, value: T, in directory: URL? = nil) {
        guard let url = fileURL(for: key, directory: directory) else {
            return
        }
        writeQueue.async {
            guard let data = try? encoder.encode(value) else { return }
            writeBytesIfChanged(data, to: url)
        }
    }

    public static func saveSync<T: Encodable>(_ key: String, value: T, in directory: URL? = nil) {
        guard let url = fileURL(for: key, directory: directory),
              let data = try? encoder.encode(value)
        else {
            return
        }
        writeQueue.sync {
            writeBytesIfChanged(data, to: url)
        }
    }

    public static func remove(_ key: String, in directory: URL? = nil) {
        guard let url = fileURL(for: key, directory: directory) else { return }
        writeQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public static func clearAll(in directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("happyclaw-state", isDirectory: true)
        guard let dir else { return }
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
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: .atomic)
        #endif
    }
}

/// Coalesces overlapping refreshes per logical domain key (adapted from Persona's `CoalescedRefresh`, MIT)
/// with optional stale-while-revalidate TTL so switching tabs never storms the server.
@MainActor
public final class HCCoalescedRefresh {
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var generation = UUID()
    private var lastSucceededAt: [String: Date] = [:]

    public init() {}

    public func isFresh(_ key: String, ttl: TimeInterval, now: Date = Date()) -> Bool {
        guard let last = lastSucceededAt[key] else { return false }
        return now.timeIntervalSince(last) < ttl
    }

    /// Runs `operation` for `key`, joining any in-flight task for the same key and skipping
    /// redundant fetches when within `ttl` (unless `force == true`).
    public func run(
        key: String,
        ttl: TimeInterval = 30,
        force: Bool = false,
        operation: @escaping @MainActor () async -> Bool
    ) async {
        if !force && isFresh(key, ttl: ttl) {
            return
        }
        if let existing = inFlight[key] {
            await existing.value
            return
        }

        let generation = self.generation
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

    public func invalidate(_ key: String) {
        lastSucceededAt.removeValue(forKey: key)
    }

    public func resetAll() {
        generation = UUID()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        lastSucceededAt.removeAll()
    }
}
