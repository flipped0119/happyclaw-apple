import Foundation

public struct FileETagCacheEntry: Codable, Sendable, Equatable {
    public let cacheKey: String
    public let filename: String
    public var etag: String
    public let contentType: String?
    public let sizeBytes: Int
    public var lastAccessAt: Date

    public init(cacheKey: String, filename: String, etag: String, contentType: String?,
                sizeBytes: Int, lastAccessAt: Date) {
        self.cacheKey = cacheKey
        self.filename = filename
        self.etag = etag
        self.contentType = contentType
        self.sizeBytes = sizeBytes
        self.lastAccessAt = lastAccessAt
    }
}

public struct FileETagCachePolicy: Sendable {
    public let maxTotalBytes: Int
    public let maxSingleEntryBytes: Int

    public init(maxTotalBytes: Int = 128 * 1024 * 1024, maxSingleEntryBytes: Int = 64 * 1024 * 1024) {
        self.maxTotalBytes = max(0, maxTotalBytes)
        self.maxSingleEntryBytes = max(0, min(maxSingleEntryBytes, maxTotalBytes))
    }

    public static func evictionTargets(entries: [FileETagCacheEntry], addingBytes: Int,
                                       maxTotalBytes: Int) -> [FileETagCacheEntry] {
        var available = max(0, maxTotalBytes) - max(0, addingBytes)
        let newestFirst = entries.sorted {
            let lhs = $0.lastAccessAt.timeIntervalSinceReferenceDate
            let rhs = $1.lastAccessAt.timeIntervalSinceReferenceDate
            if lhs == rhs { return $0.cacheKey > $1.cacheKey }
            return lhs > rhs
        }
        for (index, entry) in newestFirst.enumerated() {
            guard entry.sizeBytes >= 0, entry.sizeBytes <= available else {
                return newestFirst[index...].reversed()
            }
            available -= entry.sizeBytes
        }
        return []
    }
}
