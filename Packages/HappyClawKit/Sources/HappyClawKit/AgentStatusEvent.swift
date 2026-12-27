public struct AgentStatusEvent: Sendable, Equatable {
    public let workspaceJid: String
    public let agentId: String
    public let status: String
    public let name: String?
    public let kind: String?
    public let prompt: String?
    public let resultSummary: String?
    public let titleGenerating: Bool?
    public let spawnedFromJid: String?
    public let sourceKindPatch: OptionalPatchValue<String>

    public var sourceKind: String? {
        guard case let .set(value) = sourceKindPatch else { return nil }
        return value
    }

    public var isRemoved: Bool { resultSummary == "__removed__" }
    public var runtimeJid: String {
        SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: agentId)
    }

    public init(
        workspaceJid: String, agentId: String, status: String,
        name: String? = nil, kind: String? = nil, prompt: String? = nil,
        resultSummary: String? = nil, titleGenerating: Bool? = nil, spawnedFromJid: String? = nil,
        sourceKindPatch: OptionalPatchValue<String> = .unchanged
    ) {
        self.workspaceJid = workspaceJid
        self.agentId = agentId
        self.status = status
        self.name = name
        self.kind = kind
        self.prompt = prompt
        self.resultSummary = resultSummary
        self.titleGenerating = titleGenerating
        self.spawnedFromJid = spawnedFromJid
        self.sourceKindPatch = sourceKindPatch
    }
}
