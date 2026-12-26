import CryptoKit
import Foundation

public struct MessageAttachment: Codable, Sendable, Equatable, Identifiable {
    public let type: String
    public let data: String
    public let mimeType: String?
    public let name: String?
    public let hasOriginal: Bool?
    public let originalBytes: Int?
    public let path: String?
    public let size: Int?
    public let agentId: String?
    public let unavailable: Bool?
    public let hidden: Bool?

    /// Lazily derived and shared across value copies; JSON decoding does no image decoding or hashing.
    private let digestStorage: AttachmentDigest
    public var contentDigest: String { digestStorage.value }

    enum CodingKeys: String, CodingKey {
        case type, data, mimeType, name, hasOriginal, originalBytes, path, size, agentId, unavailable, hidden
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case agent_id, mime_type
    }

    public var id: String {
        if isFile {
            return "\(type):\(agentId ?? ""):\(path ?? ""):\(name ?? ""):\(contentDigest)"
        }
        return "\(type):\(mimeType ?? ""):\(contentDigest)"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        self.init(
            type: (try? c.decodeIfPresent(String.self, forKey: .type)) ?? "",
            data: (try? c.decodeIfPresent(String.self, forKey: .data)) ?? "",
            mimeType: (try? c.decodeIfPresent(String.self, forKey: .mimeType))
                ?? (try? legacy.decodeIfPresent(String.self, forKey: .mime_type)),
            name: try? c.decodeIfPresent(String.self, forKey: .name),
            hasOriginal: try? c.decodeIfPresent(Bool.self, forKey: .hasOriginal),
            originalBytes: try? c.decodeIfPresent(Int.self, forKey: .originalBytes),
            path: try? c.decodeIfPresent(String.self, forKey: .path),
            size: try? c.decodeIfPresent(Int.self, forKey: .size),
            agentId: (try? c.decodeIfPresent(String.self, forKey: .agentId))
                ?? (try? legacy.decodeIfPresent(String.self, forKey: .agent_id)),
            unavailable: try? c.decodeIfPresent(Bool.self, forKey: .unavailable),
            hidden: try? c.decodeIfPresent(Bool.self, forKey: .hidden)
        )
    }

    public var isImage: Bool {
        unavailable != true
            && type != "file"
            && (type == "image" || (mimeType?.hasPrefix("image/") ?? false))
            && (!data.isEmpty || hasOriginal == true)
    }

    public var isFile: Bool {
        hidden != true
            && type == "file"
            && !(path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public var decodedData: Data? {
        Data(base64Encoded: data, options: .ignoreUnknownCharacters)
    }

    public init(
        type: String = "image",
        data: String,
        mimeType: String? = "image/jpeg",
        name: String? = nil,
        hasOriginal: Bool? = nil,
        originalBytes: Int? = nil,
        path: String? = nil,
        size: Int? = nil,
        agentId: String? = nil,
        unavailable: Bool? = nil,
        hidden: Bool? = nil
    ) {
        self.type = type
        self.data = data
        self.mimeType = mimeType
        self.name = name
        self.hasOriginal = hasOriginal
        self.originalBytes = originalBytes
        self.path = path
        self.size = size
        self.agentId = agentId
        self.unavailable = unavailable
        self.hidden = hidden
        self.digestStorage = AttachmentDigest(data)
    }
}

private final class AttachmentDigest: @unchecked Sendable, Equatable {
    private let source: String
    private let lock = NSLock()
    private var cached: String?
    init(_ source: String) { self.source = source }
    static func == (lhs: AttachmentDigest, rhs: AttachmentDigest) -> Bool { lhs === rhs || lhs.source == rhs.source }
    var value: String {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let bytes = Data(base64Encoded: source, options: .ignoreUnknownCharacters) ?? Data(source.utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        cached = digest
        return digest
    }
}
