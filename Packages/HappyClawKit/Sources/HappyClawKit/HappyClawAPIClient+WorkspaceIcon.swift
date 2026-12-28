import Foundation

extension HappyClawAPIClient {
    public func updateWorkspaceIcon(jid: String, iconEmoji: String?) async throws -> String? {
        struct Patch: Encodable {
            enum CodingKeys: String, CodingKey { case iconEmoji = "icon_emoji" }
            let normalized: String?

            func encode(to encoder: Encoder) throws {
                var keys = encoder.container(keyedBy: CodingKeys.self)
                try keys.encode(normalized, forKey: .iconEmoji)
            }
        }

        struct Echo: Decodable {
            enum Keys: String, CodingKey { case success, icon_emoji, iconEmoji }
            let icon: String?

            init(from decoder: Decoder) throws {
                let keys = try decoder.container(keyedBy: Keys.self)
                // Missing acknowledgement on an older server must not clear a local fallback.
                guard try keys.decodeIfPresent(Bool.self, forKey: .success) != false,
                      keys.contains(.icon_emoji) || keys.contains(.iconEmoji) else {
                    throw HappyClawAPIError.decodingError("服务器未确认工作区图标")
                }
                let key: Keys = keys.contains(.icon_emoji) ? .icon_emoji : .iconEmoji
                icon = try WorkspaceGroup.normalizedIcon(keys.decodeIfPresent(String.self, forKey: key))
            }
        }

        let response: Echo = try await request(
            "PATCH", path: "/api/groups/\(encodePathSegment(jid))",
            body: Patch(normalized: WorkspaceGroup.normalizedIcon(iconEmoji))
        )
        return response.icon
    }
}
