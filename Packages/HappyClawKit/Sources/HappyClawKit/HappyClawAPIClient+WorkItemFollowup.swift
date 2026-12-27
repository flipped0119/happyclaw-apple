import Foundation

public enum WorkItemFollowupDelivery: RawRepresentable, Codable, Hashable, Sendable, Equatable {
    case steered, started, queued, waiting
    case unknown(String)

    public init(rawValue: String) {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch value {
        case "steered": self = .steered
        case "started": self = .started
        case "queued": self = .queued
        case "waiting": self = .waiting
        default: self = .unknown(value)
        }
    }

    public var rawValue: String {
        switch self {
        case .steered: "steered"
        case .started: "started"
        case .queued: "queued"
        case .waiting: "waiting"
        case let .unknown(value): value
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: (try? container.decode(String.self)) ?? "")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct WorkItemFollowupResponse: Codable, Sendable, Equatable {
    public let item: WorkItem
    public let delivery: WorkItemFollowupDelivery

    public init(item: WorkItem, delivery: WorkItemFollowupDelivery = .queued) {
        self.item = item
        self.delivery = delivery
    }

    private enum CodingKeys: String, CodingKey {
        case item
        case delivery
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        item = try c.decode(WorkItem.self, forKey: .item)
        delivery = try c.decodeIfPresent(WorkItemFollowupDelivery.self, forKey: .delivery) ?? .queued
    }
}

public extension HappyClawAPIClient {
    static let workItemFollowupUnsupportedMessage = "当前服务端版本暂不支持直接引导或跟进后台任务，请升级服务端后再试。"

    static func isWorkItemFollowupUnsupported(_ error: HappyClawAPIError) -> Bool {
        switch error.statusCode {
        case 405, 501: return true
        case 404:
            let message = error.localizedDescription.lowercased()
            return !message.contains("工作项不存在") && !message.contains("work item not found")
        default: return false
        }
    }

    func followupWorkItem(id: String, message: String, steer: Bool = true) async throws -> WorkItemFollowupResponse {
        struct Body: Encodable {
            let message: String
            let steer: Bool
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw HappyClawAPIError.validationFailed("跟进内容不能为空") }
        do {
            return try await request(
                "POST", path: "/api/work-items/\(encodePathSegment(id))/followup",
                body: Body(message: trimmed, steer: steer)
            )
        } catch let error as HappyClawAPIError where Self.isWorkItemFollowupUnsupported(error) {
            throw HappyClawAPIError.serverError(
                status: error.statusCode ?? 404, message: Self.workItemFollowupUnsupportedMessage,
                code: error.code ?? HappyClawErrorCode.endpointNotFound.rawValue
            )
        }
    }
}
