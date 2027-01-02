import CryptoKit
import Foundation

/// Account-isolated, symlink-safe, size- and count-bounded disk LRU cache for user-approved remote
/// Markdown images (modeled after Alma `DiskCache` with strict symlink-escape prevention).
///
/// - Stored under `<baseDirectory>/HappyClaw/<safeAccountHash>/remote-image-cache` so cached
///   images never cross account boundaries and are deleted on sign-out / account switch.
/// - Separates a lightweight `indexLock` (memory-only `knownKeys` / `isIndexWarmed`) from `ioLock`
///   (filesystem I/O) so main-thread SwiftUI `firstFrame` checks never block on disk I/O or
///   synchronously scan the cache directory.
public final class HCRemoteImageDiskCache: @unchecked Sendable {
    public static let defaultCapacityBytes = 32 * 1024 * 1024
    public static let defaultMaxEntryBytes = 25 * 1024 * 1024
    public static let defaultMaxEntryCount = 512

    public let baseDirectory: URL
    public let accountHash: String
    public let directory: URL
    public let capacityBytes: Int
    public let maxEntryBytes: Int
    public let maxEntryCount: Int

    /// Protects only in-memory `knownKeys` and `indexWarmed` (microsecond-only, zero disk I/O).
    private let indexLock = NSLock()
    private var knownKeys: Set<String> = []
    private var indexWarmed = false

    /// Protects filesystem reads, writes, directory scans, and LRU eviction.
    private let ioLock = NSLock()
    private var totalBytes: Int?

    public init(
        accountHash: String,
        baseDirectory: URL = URL.cachesDirectory,
        capacityBytes: Int = HCRemoteImageDiskCache.defaultCapacityBytes,
        maxEntryBytes: Int = HCRemoteImageDiskCache.defaultMaxEntryBytes,
        maxEntryCount: Int = HCRemoteImageDiskCache.defaultMaxEntryCount
    ) {
        let safeHash = accountHash.count == 64 && accountHash.allSatisfy(\.isHexDigit)
            ? accountHash
            : FileETagDiskCache.digest(Data(accountHash.utf8))
        self.baseDirectory = baseDirectory
        self.accountHash = safeHash
        self.directory = baseDirectory
            .appending(path: "HappyClaw/\(safeHash)/remote-image-cache", directoryHint: .isDirectory)
        self.capacityBytes = max(1, capacityBytes)
        self.maxEntryBytes = max(1, min(maxEntryBytes, self.capacityBytes))
        self.maxEntryCount = max(1, maxEntryCount)
    }

    /// Deterministic 64-char hex filename for a remote URL so arbitrary URL characters never reach
    /// the filesystem.
    public static func key(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the on-disk key index has been warmed off-main.
    public var isIndexWarmed: Bool {
        indexLock.withLock { indexWarmed }
    }

    /// Non-blocking O(1) memory-only existence check safe to call on SwiftUI's main-thread first
    /// frame. Never blocks on disk I/O or scans the filesystem; call `warmIndex()` off-main at
    /// account bind time, and use `load(for:)` off-main when `isIndexWarmed == false`.
    public func containsInMemoryIndex(url: URL) -> Bool {
        let fileKey = Self.key(for: url)
        return indexLock.withLock { knownKeys.contains(fileKey) }
    }

    /// Convenience existence check: returns the O(1) in-memory result when warmed, or scans once
    /// when called from background/tests without prior warming.
    public func contains(url: URL) -> Bool {
        let fileKey = Self.key(for: url)
        if let hit: Bool = indexLock.withLock({ indexWarmed ? knownKeys.contains(fileKey) : nil }) {
            return hit
        }
        warmIndex()
        return indexLock.withLock { knownKeys.contains(fileKey) }
    }

    /// Builds the in-memory key index from disk (call off the main actor after binding an account).
    public func warmIndex() {
        ioLock.withLock {
            ensureIndexedIOLocked()
        }
    }

    /// Loads cached bytes for `url` and refreshes its LRU timestamp. Rejects symlinked directories
    /// or files that attempt to escape `baseDirectory`. Call off the main actor.
    public func load(for url: URL) -> Data? {
        let fileKey = Self.key(for: url)
        return ioLock.withLock {
            ensureIndexedIOLocked()
            let present = indexLock.withLock { knownKeys.contains(fileKey) }
            guard present else { return nil }
            guard isSafeDirectoryChainIOLocked(mustExist: true) else { return nil }
            let fileURL = directory.appending(component: fileKey)
            guard isSafeRegularFileIOLocked(fileURL) else {
                indexLock.withLock { _ = knownKeys.remove(fileKey) }
                return nil
            }
            guard let data = try? Data(contentsOf: fileURL), !data.isEmpty, data.count <= maxEntryBytes else {
                indexLock.withLock { _ = knownKeys.remove(fileKey) }
                return nil
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            return data
        }
    }

    /// Stores `data` for `url` atomically and evicts least-recently-used files when total size
    /// exceeds `capacityBytes` or file count exceeds `maxEntryCount`. Call off the main actor.
    @discardableResult
    public func store(_ data: Data, for url: URL) -> Bool {
        guard !data.isEmpty, data.count <= maxEntryBytes else { return false }
        let fileKey = Self.key(for: url)
        return ioLock.withLock {
            guard isSafeDirectoryChainIOLocked(mustExist: false) else { return false }
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return false
            }
            guard isSafeDirectoryChainIOLocked(mustExist: true) else { return false }
            ensureIndexedIOLocked()

            let fileURL = directory.appending(component: fileKey)
            if fm.fileExists(atPath: fileURL.path), isSymbolicLinkIOLocked(atPath: fileURL.path) {
                return false
            }
            let oldSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            do {
                try data.write(to: fileURL, options: [.atomic])
            } catch {
                return false
            }
            guard isSafeRegularFileIOLocked(fileURL) else {
                try? fm.removeItem(at: fileURL)
                indexLock.withLock { _ = knownKeys.remove(fileKey) }
                return false
            }
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            let countAfterInsert = indexLock.withLock { () -> Int in
                knownKeys.insert(fileKey)
                return knownKeys.count
            }
            var nextTotal = (totalBytes ?? scanEntriesIOLocked().reduce(0) { $0 + $1.size }) + data.count - oldSize
            if nextTotal > capacityBytes || countAfterInsert > maxEntryCount {
                let byteTarget = max(data.count, capacityBytes * 9 / 10)
                nextTotal = trimIOLocked(toBytes: byteTarget, maxCount: maxEntryCount, keeping: fileKey)
            }
            totalBytes = max(0, nextTotal)
            return true
        }
    }

    /// Removes a single cached remote image if present.
    public func remove(for url: URL) {
        let fileKey = Self.key(for: url)
        ioLock.withLock {
            guard isSafeDirectoryChainIOLocked(mustExist: true) else { return }
            let fileURL = directory.appending(component: fileKey)
            guard !isSymbolicLinkIOLocked(atPath: fileURL.path) else { return }
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if (try? FileManager.default.removeItem(at: fileURL)) != nil {
                indexLock.withLock { _ = knownKeys.remove(fileKey) }
                if let current = totalBytes {
                    totalBytes = max(0, current - size)
                }
            }
        }
    }

    /// Clears this account's remote image cache directory safely (refusing to follow symlinks).
    /// Acquires `ioLock` before clearing `indexLock` so concurrent `warmIndex()` / `store()` calls
    /// cannot republish stale keys after the directory has been deleted.
    public func removeAll() {
        ioLock.withLock {
            let fm = FileManager.default
            if fm.fileExists(atPath: directory.path), isSafeDirectoryChainIOLocked(mustExist: true) {
                try? fm.removeItem(at: directory)
            }
            totalBytes = 0
            indexLock.withLock {
                knownKeys.removeAll()
                indexWarmed = true
            }
        }
    }

    /// Current cached byte count (for diagnostics and tests).
    public func currentTotalBytes() -> Int {
        ioLock.withLock {
            ensureIndexedIOLocked()
            return totalBytes ?? 0
        }
    }

    /// Current cached file count (for diagnostics and tests).
    public func currentEntryCount() -> Int {
        ioLock.withLock {
            ensureIndexedIOLocked()
            return indexLock.withLock { knownKeys.count }
        }
    }

    // MARK: - Symlink Safety & LRU Helpers (Caller Holds `ioLock`)

    private func isSymbolicLinkIOLocked(atPath path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    private func resolvedBasePathIOLocked() -> String {
        let resolved = baseDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        return resolved.hasSuffix("/") ? resolved : resolved + "/"
    }

    /// Verifies that no controlled path component (`HappyClaw`, `<accountHash>`, `remote-image-cache`)
    /// is a symlink and that any existing directory resolves strictly inside `baseDirectory`.
    private func isSafeDirectoryChainIOLocked(mustExist: Bool) -> Bool {
        let fm = FileManager.default
        let basePrefix = resolvedBasePathIOLocked()
        let components = [
            baseDirectory.appending(path: "HappyClaw", directoryHint: .isDirectory),
            baseDirectory.appending(path: "HappyClaw/\(accountHash)", directoryHint: .isDirectory),
            directory,
        ]
        for dir in components {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: dir.path, isDirectory: &isDir)
            if isSymbolicLinkIOLocked(atPath: dir.path) {
                return false
            }
            if exists {
                guard isDir.boolValue else { return false }
                let resolved = dir.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved.hasPrefix(basePrefix) else { return false }
            } else if mustExist {
                return false
            }
        }
        return true
    }

    private func isSafeRegularFileIOLocked(_ url: URL) -> Bool {
        guard !isSymbolicLinkIOLocked(atPath: url.path) else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType,
              type == .typeRegular else {
            return false
        }
        let resolvedDir = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let dirPrefix = resolvedDir.hasSuffix("/") ? resolvedDir : resolvedDir + "/"
        let resolvedFile = url.resolvingSymlinksInPath().standardizedFileURL.path
        return resolvedFile.hasPrefix(dirPrefix)
    }

    private func ensureIndexedIOLocked() {
        let alreadyWarmed = indexLock.withLock { indexWarmed }
        guard !alreadyWarmed else { return }
        guard isSafeDirectoryChainIOLocked(mustExist: true) else {
            indexLock.withLock {
                knownKeys.removeAll()
                indexWarmed = true
            }
            totalBytes = 0
            return
        }
        let entries = scanEntriesIOLocked()
        indexLock.withLock {
            knownKeys = Set(entries.map(\.key))
            indexWarmed = true
        }
        totalBytes = entries.reduce(0) { $0 + $1.size }
    }

    private struct DiskEntry {
        let key: String
        let url: URL
        let size: Int
        let modifiedAt: Date
    }

    private func scanEntriesIOLocked() -> [DiskEntry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var out: [DiskEntry] = []
        for url in urls {
            let name = url.lastPathComponent
            guard name.count == 64, name.allSatisfy(\.isHexDigit) else { continue }
            guard isSafeRegularFileIOLocked(url),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true else {
                continue
            }
            out.append(DiskEntry(
                key: name,
                url: url,
                size: values.fileSize ?? 0,
                modifiedAt: values.contentModificationDate ?? .distantPast
            ))
        }
        return out
    }

    private func trimIOLocked(toBytes limitBytes: Int, maxCount: Int, keeping protectedKey: String) -> Int {
        let entries = scanEntriesIOLocked().sorted { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
            return lhs.key < rhs.key
        }
        var size = entries.reduce(0) { $0 + $1.size }
        var remaining = entries.count
        var evicted: [String] = []
        for entry in entries where (size > limitBytes || remaining > maxCount) {
            if entry.key == protectedKey { continue }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                size -= entry.size
                remaining -= 1
                evicted.append(entry.key)
            }
        }
        if !evicted.isEmpty {
            indexLock.withLock {
                for key in evicted {
                    knownKeys.remove(key)
                }
            }
        }
        return max(0, size)
    }
}
