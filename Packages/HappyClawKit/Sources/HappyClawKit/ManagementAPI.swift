import Foundation

public extension HappyClawAPIClient {
    func channelAccount(id: String) async throws -> HCJSON {
        let result: HCJSON = try await request("GET", path: "/api/channel-accounts/\(encodePathSegment(id))")
        return result["account"]
    }
}

public extension HappyClawAPIClient {
}

public extension HappyClawAPIClient {
}

public extension HappyClawAPIClient {
}
