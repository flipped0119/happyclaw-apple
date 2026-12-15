import Foundation

extension MessageAttachment {
    private struct LossyElement: Decodable {
        let value: MessageAttachment
        init(from decoder: any Decoder) throws {
            if let decoded = try? MessageAttachment(from: decoder) {
                value = decoded
            } else {
                value = MessageAttachment(type: "", data: "")
            }
        }
    }

    /// Decodes an attachments JSON array lossily while preserving every item's original server index
    /// (required so `/messages/:id/attachments/:index/original` matches the server's raw array even
    /// when non-image entries such as `automation_run_context` precede an image).
    static func decodeLossyList(from data: Data) -> [MessageAttachment]? {
        guard let wrapped = try? JSONDecoder().decode([LossyElement].self, from: data),
              !wrapped.isEmpty else { return nil }
        let items = wrapped.map(\.value)
        guard items.contains(where: { $0.isImage || $0.isFile || !$0.data.isEmpty || !$0.type.isEmpty }) else { return nil }
        return items
    }

    static func decodeLossyList<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) -> [MessageAttachment]? {
        if let wrapped = try? container.decodeIfPresent([LossyElement].self, forKey: key),
           !wrapped.isEmpty {
            let items = wrapped.map(\.value)
            if items.contains(where: { $0.isImage || $0.isFile || !$0.data.isEmpty || !$0.type.isEmpty }) {
                return items
            }
        }
        if let rawString = try? container.decodeIfPresent(String.self, forKey: key),
           !rawString.isEmpty,
           let data = rawString.data(using: .utf8) {
            return decodeLossyList(from: data)
        }
        return nil
    }
}
