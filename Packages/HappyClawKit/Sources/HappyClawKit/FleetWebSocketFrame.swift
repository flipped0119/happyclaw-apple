import Foundation

/// Directed per-device WebSocket `fleet_snapshot` frame sent exclusively to authenticated,
/// device-bound sockets (RFC-0002 §2.5).
///
/// Accepts both WS camelCase top-level keys (`fleetInstanceId`, `createdPrivacyEpoch`, `bindingTag`,
/// `globalHidePreview`, `eventTs`, `contentState`) and REST snake_case equivalents.
public struct FleetSnapshotWireFrame: Codable, Equatable, Hashable, Sendable {
    public let fleetInstanceId: String
    public let createdPrivacyEpoch: Int
    public let bindingTag: String
    public let globalHidePreview: Bool
    public let rev: Int64
    public let eventTs: Int64
    public let state: String
    public let contentState: HCFleetWireState

    public init(
        fleetInstanceId: String,
        createdPrivacyEpoch: Int,
        bindingTag: String,
        globalHidePreview: Bool,
        rev: Int64,
        eventTs: Int64,
        state: String,
        contentState: HCFleetWireState
    ) {
        self.fleetInstanceId = fleetInstanceId
        self.createdPrivacyEpoch = createdPrivacyEpoch
        self.bindingTag = bindingTag
        self.globalHidePreview = globalHidePreview
        self.rev = rev
        self.eventTs = eventTs
        self.state = state
        self.contentState = contentState
    }

    private enum CamelKeys: String, CodingKey {
        case fleetInstanceId
        case createdPrivacyEpoch
        case bindingTag
        case globalHidePreview
        case rev
        case eventTs
        case state
        case contentState
    }

    private enum SnakeKeys: String, CodingKey {
        case fleet_instance_id
        case created_privacy_epoch
        case binding_tag
        case global_hide_preview
        case rev
        case event_ts
        case state
        case content_state
    }

    public init(from decoder: Decoder) throws {
        let camel = try decoder.container(keyedBy: CamelKeys.self)
        let snake = try decoder.container(keyedBy: SnakeKeys.self)

        guard let fleetInstanceId = (try? camel.decode(String.self, forKey: .fleetInstanceId))
            ?? (try? snake.decode(String.self, forKey: .fleet_instance_id)),
              !fleetInstanceId.isEmpty else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "fleet_snapshot missing fleetInstanceId"
            ))
        }
        guard let bindingTag = (try? camel.decode(String.self, forKey: .bindingTag))
            ?? (try? snake.decode(String.self, forKey: .binding_tag)),
              !bindingTag.isEmpty else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "fleet_snapshot missing bindingTag"
            ))
        }
        guard let state = (try? camel.decode(String.self, forKey: .state))
            ?? (try? snake.decode(String.self, forKey: .state)),
              !state.isEmpty else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "fleet_snapshot missing state"
            ))
        }
        guard let contentState = (try? camel.decode(HCFleetWireState.self, forKey: .contentState))
            ?? (try? snake.decode(HCFleetWireState.self, forKey: .content_state)) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "fleet_snapshot missing contentState"
            ))
        }

        self.fleetInstanceId = fleetInstanceId
        self.createdPrivacyEpoch = (try? camel.decode(Int.self, forKey: .createdPrivacyEpoch))
            ?? (try? snake.decode(Int.self, forKey: .created_privacy_epoch))
            ?? 1
        self.bindingTag = bindingTag
        // Fail closed to `true` when `globalHidePreview` is omitted or invalid.
        self.globalHidePreview = (try? camel.decode(Bool.self, forKey: .globalHidePreview))
            ?? (try? snake.decode(Bool.self, forKey: .global_hide_preview))
            ?? true
        self.rev = (try? camel.decode(Int64.self, forKey: .rev))
            ?? (try? snake.decode(Int64.self, forKey: .rev))
            ?? contentState.rev
        self.eventTs = (try? camel.decode(Int64.self, forKey: .eventTs))
            ?? (try? snake.decode(Int64.self, forKey: .event_ts))
            ?? contentState.eventTs
        self.state = state
        self.contentState = contentState
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CamelKeys.self)
        try c.encode(fleetInstanceId, forKey: .fleetInstanceId)
        try c.encode(createdPrivacyEpoch, forKey: .createdPrivacyEpoch)
        try c.encode(bindingTag, forKey: .bindingTag)
        try c.encode(globalHidePreview, forKey: .globalHidePreview)
        try c.encode(rev, forKey: .rev)
        try c.encode(eventTs, forKey: .eventTs)
        try c.encode(state, forKey: .state)
        try c.encode(contentState, forKey: .contentState)
    }

    public static func decode(from data: Data) -> FleetSnapshotWireFrame? {
        try? JSONDecoder().decode(FleetSnapshotWireFrame.self, from: data)
    }
}
