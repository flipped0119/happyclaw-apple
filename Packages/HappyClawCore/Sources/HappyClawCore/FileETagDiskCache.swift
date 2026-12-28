import CryptoKit
import Foundation

public struct CachedFileEntry: Sendable {
    public let data: Data
    public let etag: String
    public let contentType: String?
}

public actor FileETagDiskCache {
    public nonisolated let directory: URL
    private let policy: FileETagCachePolicy
    private let enabled: Bool
    private var entries: [String: FileETagCacheEntry] = [:]
    private var loaded = false
    private var index: URL { directory.appending(component: "index.json") }

    public init(accountHash: String, baseDirectory: URL = URL.cachesDirectory,
                policy: FileETagCachePolicy = .init(), enabled: Bool = true) {
        let safeHash = accountHash.count == 64 && accountHash.allSatisfy(\.isHexDigit)
            ? accountHash : Self.digest(Data(accountHash.utf8))
        directory = baseDirectory.appending(path: "HappyClaw/\(safeHash)/file-etag-cache", directoryHint: .isDirectory)
        self.policy = policy
        self.enabled = enabled
    }

    public nonisolated static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func restore() {
        guard !loaded else { return }
        loaded = true
        guard let bytes = try? Data(contentsOf: index),
              let rows = try? JSONDecoder().decode([FileETagCacheEntry].self, from: bytes) else {
            clearAll()
            return
        }
        for row in rows where row.filename.count == 64 && row.filename.allSatisfy(\.isHexDigit)
            && (0...policy.maxSingleEntryBytes).contains(row.sizeBytes) && !row.etag.isEmpty {
            entries[row.cacheKey] = row
        }
        let keep = Set(entries.values.map(\.filename))
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where file.lastPathComponent != "index.json" && !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func save() {
        try? JSONEncoder().encode(Array(entries.values)).write(to: index, options: .atomic)
    }

    // Bind the digest to the key so identical bytes at different URLs can be evicted independently.
    private func filename(_ key: String, _ data: Data) -> String {
        var hash = SHA256()
        hash.update(data: Data(key.utf8))
        hash.update(data: data)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func load(forKey key: String) -> CachedFileEntry? {
        guard enabled else { return nil }
        restore()
        guard let entry = entries[key] else { return nil }
        let url = directory.appending(component: entry.filename)
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == entry.sizeBytes,
              let data = try? Data(contentsOf: url), data.count == entry.sizeBytes,
              filename(key, data) == entry.filename else {
            remove(forKey: key)
            return nil
        }
        touch(forKey: key)
        return CachedFileEntry(data: data, etag: entry.etag, contentType: entry.contentType)
    }

    public func store(key: String, etag: String, contentType: String?, data: Data) {
        guard enabled else { return }
        restore()
        guard data.count <= policy.maxSingleEntryBytes, !etag.isEmpty else {
            remove(forKey: key)
            return
        }
        let name = filename(key, data)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appending(component: name), options: .atomic)
        } catch { return }
        if entries[key]?.filename != name { discard(key) }
        let targets = FileETagCachePolicy.evictionTargets(entries: entries.values.filter { $0.cacheKey != key },
            addingBytes: data.count, maxTotalBytes: policy.maxTotalBytes)
        for entry in targets { discard(entry.cacheKey) }
        entries[key] = FileETagCacheEntry(cacheKey: key, filename: name, etag: etag,
            contentType: contentType, sizeBytes: data.count, lastAccessAt: Date())
        save()
    }

    public func touch(forKey key: String, etag: String? = nil, expectedETag: String? = nil) {
        guard enabled else { return }
        restore()
        guard var entry = entries[key] else { return }
        if let expectedETag, entry.etag != expectedETag { return }
        if let etag, !etag.isEmpty { entry.etag = etag }
        entry.lastAccessAt = Date()
        entries[key] = entry
        save()
    }

    private func discard(_ key: String) {
        if let old = entries.removeValue(forKey: key) {
            try? FileManager.default.removeItem(at: directory.appending(component: old.filename))
        }
    }

    public func remove(forKey key: String) {
        guard enabled else { return }
        restore()
        guard entries[key] != nil else { return }
        discard(key)
        save()
    }

    public func clearAll() {
        guard enabled else { return }
        entries.removeAll()
        loaded = true
        try? FileManager.default.removeItem(at: directory)
    }
}
