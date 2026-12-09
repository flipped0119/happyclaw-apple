import Foundation

/// One inbound WebSocket frame: the parsed event plus the sequencing metadata the server
/// attached to it. `seq` is nil for unsequenced frames and connection lifecycle events.
public struct HappyClawSocketFrame: Sendable {
    public struct ResumeAck: Sendable, Equatable {
        public let afterSeq: Int64?
        public let latestSeq: Int64
        public let replayed: Int
        public let gap: Bool
        public let streamId: String?

        public init(afterSeq: Int64?, latestSeq: Int64, replayed: Int, gap: Bool, streamId: String?) {
            self.afterSeq = afterSeq
            self.latestSeq = latestSeq
            self.replayed = replayed
            self.gap = gap
            self.streamId = streamId
        }
    }

    public let event: HappyClawSocketEvent
    public let seq: Int64?
    public let streamId: String?
    public let resumeAck: ResumeAck?

    public init(event: HappyClawSocketEvent, seq: Int64? = nil, streamId: String? = nil, resumeAck: ResumeAck? = nil) {
        self.event = event
        self.seq = seq
        self.streamId = streamId
        self.resumeAck = resumeAck
    }
}

extension HappyClawWebSocketClient {
    static func makeFrame(event: HappyClawSocketEvent, raw: String, streamId: String?) -> HappyClawSocketFrame {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return HappyClawSocketFrame(event: event, streamId: streamId)
        }
        if (json["type"] as? String) == "ws_resume_ack" {
            var gap = (json["gap"] as? Bool) ?? false
            if case let .resumed(_, eventGap) = event { gap = gap || eventGap }
            let latest = (json["latestSeq"] as? Int).map(Int64.init) ?? 0
            let ack = HappyClawSocketFrame.ResumeAck(
                afterSeq: (json["afterSeq"] as? Int).map(Int64.init),
                latestSeq: max(0, latest),
                replayed: (json["replayed"] as? Int) ?? 0,
                gap: gap,
                streamId: streamId
            )
            return HappyClawSocketFrame(event: event, streamId: streamId, resumeAck: ack)
        }
        let seq = (json["seq"] as? Int).flatMap { $0 > 0 ? Int64($0) : nil }
        return HappyClawSocketFrame(event: event, seq: seq, streamId: streamId)
    }
}
