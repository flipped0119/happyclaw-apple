import HappyClawKit

public enum HCAgentStatusSessionMergePolicy {
    public static func applyAgentStatus(
        _ event: AgentStatusEvent, to sessions: [SessionInfo], fallbackTimestamp: String
    ) -> [SessionInfo] {
        if event.isRemoved { return sessions.filter { $0.id != event.agentId } }
        let index = sessions.firstIndex { $0.id == event.agentId }
        let previous = index.map { sessions[$0] }
        let sourceKind: String?
        switch event.sourceKindPatch {
        case .unchanged: sourceKind = previous?.sourceKind
        case .clear: sourceKind = nil
        case let .set(value): sourceKind = value
        }
        let createdAt = previous?.createdAt ?? ""
        let session = SessionInfo(
            id: event.agentId, name: event.name ?? previous?.name ?? event.agentId,
            kind: event.kind ?? previous?.kind ?? "conversation", status: event.status,
            createdAt: createdAt.isEmpty ? fallbackTimestamp : createdAt,
            lastActiveAt: previous?.lastActiveAt, pinnedAt: previous?.pinnedAt,
            lastMessagePreview: previous?.lastMessagePreview, sourceKind: sourceKind,
            automationId: previous?.automationId, linkedImGroups: previous?.linkedImGroups
        )
        var updated = sessions
        if let index { updated[index] = session } else { updated.append(session) }
        return updated
    }

    public static func mergeLoadedSessions(
        _ incoming: [SessionInfo], preservingFrom previous: [SessionInfo]
    ) -> [SessionInfo] {
        let previousById = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        return incoming.map { $0.preservingSourceKind(from: previousById[$0.id]) }
    }
}
